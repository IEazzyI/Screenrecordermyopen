# Сервер подписки (ЮKassa)

Работает на Cloudflare Workers (бесплатного тарифа хватает).

1. `cd server && npx wrangler login`
2. `npx wrangler kv namespace create SUBS` — id вставить в `wrangler.toml`.
3. Секреты: `npx wrangler secret put YK_SHOP_ID`, `YK_SECRET_KEY`, `APP_TOKEN`.
4. `npx wrangler deploy` — получишь адрес вида `https://vsr-subscription.<имя>.workers.dev`.
5. В личном кабинете ЮKassa → Интеграция → HTTP-уведомления: адрес `<адрес воркера>/webhook`, событие `payment.succeeded`.
6. В `ScreenRecorder/Subscription.swift` заменить `serverURL` и `appToken` (тот же, что `APP_TOKEN`).
8. Промокоды: в Cloudflare → KV → SUBS → Add entry, ключ `promo:МОЙКОД`, значение `{"days":30,"uses":10}` (дней доступа и сколько раз можно применить). Пробный период — 3 дня, переменная `TRIAL_DAYS`.
7. Для автопродления попроси менеджера ЮKassa включить «автоплатежи» (рекуррентные платежи).
