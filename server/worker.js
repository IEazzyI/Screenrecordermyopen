// Сервер подписки Visual Screen Recorder (Cloudflare Workers + KV).
// Секреты (НЕ хранить в репозитории):
//   npx wrangler secret put YK_SHOP_ID
//   npx wrangler secret put YK_SECRET_KEY
//   npx wrangler secret put APP_TOKEN      (любая длинная строка; она же в приложении)

const DAY = 86400 * 1000;

const json = (data, status = 200) =>
  new Response(JSON.stringify(data), {
    status,
    headers: { "content-type": "application/json" },
  });

async function yk(env, method, path, body, idem) {
  const headers = {
    Authorization: "Basic " + btoa(`${env.YK_SHOP_ID}:${env.YK_SECRET_KEY}`),
    "Content-Type": "application/json",
  };
  if (idem) headers["Idempotence-Key"] = idem;
  const res = await fetch("https://api.yookassa.ru/v3" + path, {
    method,
    headers,
    body: body ? JSON.stringify(body) : undefined,
  });
  const data = await res.json();
  if (!res.ok) throw new Error(data.description || `YooKassa ${res.status}`);
  return data;
}

const getSub = async (env, device) =>
  JSON.parse((await env.SUBS.get("sub:" + device)) || "null") || {};
const putSub = (env, device, sub) =>
  env.SUBS.put("sub:" + device, JSON.stringify(sub));

function validDevice(id) {
  return typeof id === "string" && /^[A-Za-z0-9-]{16,64}$/.test(id);
}

function paymentBody(env, device, extra) {
  return {
    amount: { value: env.PRICE_RUB, currency: "RUB" },
    capture: true,
    description: "Visual Screen Recorder — подписка на 30 дней",
    metadata: { device },
    ...extra,
  };
}

export default {
  async fetch(req, env) {
    const url = new URL(req.url);

    // Уведомление от ЮKassa. Подлинность проверяем запросом платежа по API.
    if (url.pathname === "/webhook" && req.method === "POST") {
      const event = await req.json();
      const id = event?.object?.id;
      if (event?.event !== "payment.succeeded" || !id) return json({ ok: true });

      const payment = await yk(env, "GET", `/payments/${id}`);
      if (payment.status !== "succeeded" || !payment.paid) return json({ ok: true });

      const device = payment.metadata?.device;
      if (!validDevice(device)) return json({ ok: true });

      const sub = await getSub(env, device);
      if ((sub.paidIds || []).includes(id)) return json({ ok: true }); // уже учтён

      const now = Date.now();
      const base = Math.max(now, sub.expires || 0);
      sub.expires = base + Number(env.PERIOD_DAYS) * DAY;
      sub.paidIds = [...(sub.paidIds || []).slice(-20), id];
      if (payment.payment_method?.saved) {
        sub.methodId = payment.payment_method.id;
        if (sub.autoRenew === undefined) sub.autoRenew = true;
      }
      await putSub(env, device, sub);
      return json({ ok: true });
    }

    // Дальше — запросы приложения, они подписаны общим токеном.
    if (req.headers.get("x-app-token") !== env.APP_TOKEN) {
      return json({ error: "unauthorized" }, 401);
    }

    if (url.pathname === "/status" && req.method === "GET") {
      const device = url.searchParams.get("device");
      if (!validDevice(device)) return json({ error: "bad device" }, 400);
      const sub = await getSub(env, device);
      return json({
        active: (sub.expires || 0) > Date.now(),
        expires: sub.expires || 0,
        autoRenew: !!(sub.autoRenew && sub.methodId),
        trialAvailable: !sub.trialUsed,
      });
    }

    if (url.pathname === "/buy" && req.method === "POST") {
      const { device } = await req.json();
      if (!validDevice(device)) return json({ error: "bad device" }, 400);
      const payment = await yk(
        env,
        "POST",
        "/payments",
        paymentBody(env, device, {
          save_payment_method: true,
          confirmation: { type: "redirect", return_url: env.RETURN_URL },
        }),
        crypto.randomUUID()
      );
      return json({ url: payment.confirmation?.confirmation_url });
    }

    // Пробный период: один раз на устройство.
    if (url.pathname === "/trial" && req.method === "POST") {
      const { device } = await req.json();
      if (!validDevice(device)) return json({ error: "bad device" }, 400);
      const sub = await getSub(env, device);
      if (sub.trialUsed) return json({ error: "trial_used" }, 409);
      sub.trialUsed = true;
      sub.expires = Math.max(Date.now(), sub.expires || 0) + Number(env.TRIAL_DAYS || 3) * DAY;
      await putSub(env, device, sub);
      return json({ ok: true });
    }

    // Промокод. Создать: в KV ключ promo:КОД, значение {"days":30,"uses":10}.
    if (url.pathname === "/redeem" && req.method === "POST") {
      const { device, code } = await req.json();
      if (!validDevice(device) || typeof code !== "string") return json({ error: "bad request" }, 400);
      const name = code.trim().toUpperCase();
      const raw = await env.SUBS.get("promo:" + name);
      if (!raw) return json({ error: "not_found" }, 404);
      const promo = JSON.parse(raw);
      if (!(promo.uses > 0)) return json({ error: "exhausted" }, 410);
      const sub = await getSub(env, device);
      if ((sub.codes || []).includes(name)) return json({ error: "already_used" }, 409);
      promo.uses -= 1;
      await env.SUBS.put("promo:" + name, JSON.stringify(promo));
      sub.codes = [...(sub.codes || []), name];
      sub.expires = Math.max(Date.now(), sub.expires || 0) + Number(promo.days || 30) * DAY;
      await putSub(env, device, sub);
      return json({ ok: true, days: promo.days });
    }

    if (url.pathname === "/cancel" && req.method === "POST") {
      const { device } = await req.json();
      if (!validDevice(device)) return json({ error: "bad device" }, 400);
      const sub = await getSub(env, device);
      sub.autoRenew = false;
      await putSub(env, device, sub);
      return json({ ok: true });
    }

    return json({ error: "not found" }, 404);
  },

  // Автопродление: за сутки до конца списываем 200 ₽ с сохранённого способа оплаты.
  async scheduled(_event, env) {
    const now = Date.now();
    let cursor;
    do {
      const page = await env.SUBS.list({ prefix: "sub:", cursor });
      for (const key of page.keys) {
        const device = key.name.slice(4);
        const sub = await getSub(env, device);
        if (!sub.autoRenew || !sub.methodId) continue;
        if ((sub.expires || 0) - now > DAY) continue;
        if (sub.lastCharge && now - sub.lastCharge < 20 * 3600 * 1000) continue;
        sub.lastCharge = now;
        await putSub(env, device, sub);
        try {
          await yk(
            env,
            "POST",
            "/payments",
            paymentBody(env, device, { payment_method_id: sub.methodId }),
            `renew-${device}-${Math.floor(now / DAY)}`
          );
        } catch (e) {
          console.log("renew failed", device, e.message);
        }
      }
      cursor = page.list_complete ? undefined : page.cursor;
    } while (cursor);
  },
};
