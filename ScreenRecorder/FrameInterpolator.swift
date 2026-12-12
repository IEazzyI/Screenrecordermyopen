
import AVFoundation
import CoreImage
import Vision
import CoreVideo

enum FrameInterpolator {

    private static let outputFPS: Int32 = 60
    private static let holdThreshold = 0.35

    enum Failure: LocalizedError {
        case noVideo
        case reader(String)
        case writer(String)
        case export(String)

        var errorDescription: String? {
            switch self {
            case .noVideo:
                return "В файле нет видеодорожки."
            case .reader(let message):
                return "Ошибка чтения: \(message)"
            case .writer(let message):
                return "Ошибка записи: \(message)"
            case .export(let message):
                return "Ошибка экспорта: \(message)"
            }
        }
    }

    static func interpolateTo60(
        source: URL,
        destination: URL,
        progress: @escaping (Double) -> Void
    ) async throws {

        let asset = AVURLAsset(url: source)

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp4")

        defer {
            try? FileManager.default.removeItem(at: temp)
        }

        try await renderVideo(
            asset: asset,
            destination: temp,
            progress: progress
        )

        try await mux(
            video: temp,
            audioFrom: asset,
            destination: destination
        )
    }

    // MARK: - Rendering

    private static func renderVideo(
        asset: AVURLAsset,
        destination: URL,
        progress: @escaping (Double) -> Void
    ) async throws {

        guard let track = try await asset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let duration = max(
            try await asset.load(.duration).seconds,
            0.001
        )

        let width = Int(naturalSize.width)
        let height = Int(naturalSize.height)

        let reader = try AVAssetReader(asset: asset)

        let readerOutput = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA
            ]
        )

        guard reader.canAdd(readerOutput) else {
            throw Failure.reader("Не удалось добавить видеодорожку")
        }

        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destination)

        let writer = try AVAssetWriter(
            url: destination,
            fileType: .mp4
        )

        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 20_000_000,
                    AVVideoExpectedSourceFrameRateKey: 60
                ]
            ]
        )

        input.transform = transform

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )

        guard writer.canAdd(input) else {
            throw Failure.writer("Не удалось добавить видеовход")
        }

        writer.add(input)

        guard reader.startReading() else {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Unknown"
            )
        }

        guard writer.startWriting() else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Unknown"
            )
        }

        let context = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false
        ])

        let frameDuration = CMTime(
            value: 1,
            timescale: outputFPS
        )

        var previous: CVPixelBuffer?
        var previousTime = CMTime.zero
        var startTime = CMTime.zero
        var outputIndex: Int64 = 0

        func append(_ buffer: CVPixelBuffer) async throws {

            while !input.isReadyForMoreMediaData {

                if writer.status == .failed {
                    throw Failure.writer(
                        writer.error?.localizedDescription ?? "Unknown"
                    )
                }

                try await Task.sleep(nanoseconds: 2_000_000)
            }

            let timestamp = CMTimeAdd(
                startTime,
                CMTimeMultiply(frameDuration, multiplier: Int32(outputIndex))
            )

            guard adaptor.append(
                buffer,
                withPresentationTime: timestamp
            ) else {
                throw Failure.writer(
                    writer.error?.localizedDescription ?? "Append failed"
                )
            }

            outputIndex += 1
        }

        while let sample = readerOutput.copyNextSampleBuffer() {

            guard let current = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }

            let currentTime =
                CMSampleBufferGetPresentationTimeStamp(sample)

            guard let previousBuffer = previous else {

                previous = current
                previousTime = currentTime
                startTime = currentTime

                writer.startSession(atSourceTime: startTime)

                try await append(current)

                continue
            }

            let gap = CMTimeGetSeconds(
                CMTimeSubtract(currentTime, previousTime)
            )

            guard gap > 0 else {
                continue
            }

            while CMTimeGetSeconds(
                CMTimeAdd(
                    startTime,
                    CMTimeMultiply(
                        frameDuration,
                        multiplier: Int32(outputIndex)
                    )
                )
            ) <= currentTime.seconds + 0.000001 {

                let targetTime = CMTimeGetSeconds(
                    CMTimeAdd(
                        startTime,
                        CMTimeMultiply(
                            frameDuration,
                            multiplier: Int32(outputIndex)
                        )
                    )
                )

                let weight = min(
                    max(
                        (targetTime - previousTime.seconds) / gap,
                        0
                    ),
                    1
                )

                let frame: CVPixelBuffer

                if gap > holdThreshold {
                    frame = weight < 1 ? previousBuffer : current
                } else if weight < 0.001 {
                    frame = previousBuffer
                } else if weight > 0.999 {
                    frame = current
                } else if let result = interpolateFrame(
                    previousBuffer,
                    current,
                    weight: weight,
                    context: context,
                    adaptor: adaptor
                ) {
                    frame = result
                } else {
                    frame = weight < 0.5
                        ? previousBuffer
                        : current
                }

                try await append(frame)
            }

            previous = current
            previousTime = currentTime

            progress(
                min(currentTime.seconds / duration, 1)
            )
        }

        if reader.status == .failed {
            throw Failure.reader(
                reader.error?.localizedDescription ?? "Unknown"
            )
        }

        input.markAsFinished()

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw Failure.writer(
                writer.error?.localizedDescription ?? "Unknown"
            )
        }
    }

    // MARK: - Optical Flow

    private static func interpolateFrame(
        _ first: CVPixelBuffer,
        _ second: CVPixelBuffer,
        weight: Double,
        context: CIContext,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) -> CVPixelBuffer? {

        guard
            let forward = opticalFlow(
                from: first,
                to: second
            ),
            let backward = opticalFlow(
                from: second,
                to: first
            )
        else {
            return blend(
                first,
                second,
                weight: weight,
                context: context,
                adaptor: adaptor
            )
        }

        let imageA = CIImage(cvPixelBuffer: first)
        let imageB = CIImage(cvPixelBuffer: second)

        guard
            let warpedA = warp(
                imageA,
                flow: forward,
                amount: weight
            ),
            let warpedB = warp(
                imageB,
                flow: backward,
                amount: 1 - weight
            )
        else {
            return blend(
                first,
                second,
                weight: weight,
                context: context,
                adaptor: adaptor
            )
        }

        return render(
            warpedA,
            warpedB,
            weight: weight,
            context: context,
            adaptor: adaptor
        )
    }

    private static func opticalFlow(
        from: CVPixelBuffer,
        to: CVPixelBuffer
    ) -> CIImage? {

        let request = VNGenerateOpticalFlowRequest(
            targetedCVPixelBuffer: to
        )

        request.computationAccuracy = .veryHigh
        request.outputPixelFormat =
            kCVPixelFormatType_TwoComponent32Float

        let handler = VNImageRequestHandler(
            cvPixelBuffer: from,
            options: [:]
        )

        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observation = request.results?.first else {
            return nil
        }

        return CIImage(
            cvPixelBuffer: observation.pixelBuffer
        )
    }

    private static func warp(
        _ image: CIImage,
        flow: CIImage,
        amount: Double
    ) -> CIImage? {

        guard let filter = CIFilter(
            name: "CIDisplacementDistortion"
        ) else {
            return nil
        }

        filter.setValue(
            image,
            forKey: kCIInputImageKey
        )

        filter.setValue(
            flow,
            forKey: "inputDisplacementImage"
        )

        filter.setValue(
            max(image.extent.width, image.extent.height) * amount,
            forKey: kCIInputScaleKey
        )

        guard let output = filter.outputImage else {
            return nil
        }

        return output.cropped(to: image.extent)
    }

    // MARK: - Rendering helpers

    private static func render(
        _ first: CIImage,
        _ second: CIImage,
        weight: Double,
        context: CIContext,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) -> CVPixelBuffer? {

        guard
            let pool = adaptor.pixelBufferPool,
            let filter = CIFilter(name: "CIDissolveTransition")
        else {
            return nil
        }

        var output: CVPixelBuffer?

        guard CVPixelBufferPoolCreatePixelBuffer(
            nil,
            pool,
            &output
        ) == kCVReturnSuccess, let output else {
            return nil
        }

        filter.setValue(first, forKey: kCIInputImageKey)
        filter.setValue(second, forKey: kCIInputTargetImageKey)
        filter.setValue(weight, forKey: kCIInputTimeKey)

        guard let image = filter.outputImage else {
            return nil
        }

        context.render(image, to: output)

        return output
    }

    private static func blend(
        _ first: CVPixelBuffer,
        _ second: CVPixelBuffer,
        weight: Double,
        context: CIContext,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) -> CVPixelBuffer? {

        render(
            CIImage(cvPixelBuffer: first),
            CIImage(cvPixelBuffer: second),
            weight: weight,
            context: context,
            adaptor: adaptor
        )
    }

    // MARK: - Audio

    private static func mux(
        video: URL,
        audioFrom original: AVURLAsset,
        destination: URL
    ) async throws {

        let videoAsset = AVURLAsset(url: video)

        guard let videoTrack = try await videoAsset.loadTracks(
            withMediaType: .video
        ).first else {
            throw Failure.noVideo
        }

        let composition = AVMutableComposition()

        let videoRange = try await videoTrack.load(.timeRange)

        guard let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw Failure.export("Нет видеодорожки")
        }

        try compVideo.insertTimeRange(
            videoRange,
            of: videoTrack,
            at: videoRange.start
        )

        compVideo.preferredTransform =
            try await videoTrack.load(.preferredTransform)

        for audioTrack in try await original.loadTracks(
            withMediaType: .audio
        ) {

            let range = try await audioTrack.load(.timeRange)

            guard let compAudio = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                continue
            }

            try compAudio.insertTimeRange(
                range,
                of: audioTrack,
                at: range.start
            )
        }

        guard let session = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw Failure.export("Не удалось создать экспорт")
        }

        try? FileManager.default.removeItem(at: destination)

        session.outputURL = destination
        session.outputFileType = .mp4

        await withCheckedContinuation {
            (continuation: CheckedContinuation<Void, Never>) in

            session.exportAsynchronously {
                continuation.resume()
            }
        }

        guard session.status == .completed else {
            throw Failure.export(
                session.error?.localizedDescription ?? "Unknown"
            )
        }
    }
}
