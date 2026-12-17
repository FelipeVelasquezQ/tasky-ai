import { render, daily } from './templates.js';

const URL0 = Deno.env.get('SUPABASE_URL') ?? '';
const KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '';
const RESEND = Deno.env.get('RESEND_API_KEY') ?? '';
const FROM = Deno.env.get('TASKY_EMAIL_FROM') ?? 'Tasky <hello@tasky.live>';
const APP = Deno.env.get('TASKY_APP_URL') ?? 'https://tasky.live/';

const rest = (path: string, init: RequestInit = {}) => fetch(URL0 + '/rest/v1/' + path, { ...init, headers: { apikey: KEY, Authorization: 'Bearer ' + KEY, 'Content-Type': 'application/json', Prefer: 'return=representation', ...(init.headers ?? {}) } });
const json = (x: unknown, status = 200) => new Response(JSON.stringify(x), { status, headers: { 'Content-Type': 'application/json' } });

async function send(to: string, mail: { subject: string; html: string; text: string }) {
  const r = await fetch('https://api.resend.com/emails', { method: 'POST', headers: { Authorization: 'Bearer ' + RESEND, 'Content-Type': 'application/json' }, body: JSON.stringify({ from: FROM, to: [to], subject: mail.subject, html: mail.html, text: mail.text }) });
  if (!r.ok) throw new Error('email service ' + r.status + ': ' + (await r.text()).slice(0, 200));
}
// The hour and the day in a person's time zone.
function localNow(tz: string) {
  try {
    const p = Object.fromEntries(new Intl.DateTimeFormat('en-CA', { timeZone: tz || 'UTC', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', hourCycle: 'h23' }).formatToParts(new Date()).map((x) => [x.type, x.value]));
    return { day: p.year + '-' + p.month + '-' + p.day, hour: Number(p.hour) };
  } catch { const d = new Date(); return { day: d.toISOString().slice(0, 10), hour: d.getUTCHours() }; }
}

Deno.serve(async (req) => {
  // Only the scheduled call (with the service key) may run it.
  if ((req.headers.get('Authorization') ?? '') !== 'Bearer ' + KEY) return json({ ok: false, reason: 'not allowed' }, 401);
  if (!RESEND) return json({ ok: false, reason: 'RESEND_API_KEY is not set: emails are not set up yet' });
  const out = { sent: 0, failed: 0, daily: 0 };
  const teams = await (await rest('teams?select=id,name')).json();
  for (const t of teams) await rest('email_state', { method: 'POST', headers: { Prefer: 'resolution=merge-duplicates' }, body: JSON.stringify({ team_id: t.id, configured: true, last_run: new Date().toISOString() }) });
  // Since migration 0026 members.email is empty: each person's address lives in member_contacts.
  const contacts = await (await rest('member_contacts?select=team_id,user_id,email')).json();
  const emailOf = (team: string, uid: string) => (contacts.find((c: any) => c.team_id === team && c.user_id === uid) || {}).email || '';
  const members = (await (await rest('members?select=team_id,user_id,name,role,timezone,emails_on,email_hour')).json())
    .map((m: any) => ({ ...m, email: emailOf(m.team_id, m.user_id) }));
  const ownerOf = (team: string) => members.find((m: any) => m.team_id === team && m.role === 'owner');
  // 1. Instant emails
  const pending = await (await rest('email_outbox?select=*&sent_at=is.null&attempts=lt.5&order=created_at&limit=50')).json();
  for (const e of pending) {
    const m = members.find((x: any) => x.team_id === e.team_id && x.user_id === e.user_id);
    const mail = m && m.emails_on ? render(e.kind, e.data, { name: m.name, owner: (ownerOf(e.team_id) || {}).name, appUrl: APP }) : null;
    try {
      if (mail && m.email) { await send(m.email, mail); out.sent++; }
      await rest('email_outbox?id=eq.' + e.id, { method: 'PATCH', body: JSON.stringify({ sent_at: new Date().toISOString(), attempts: e.attempts + 1 }) });
    } catch (err) {
      out.failed++;
      await rest('email_outbox?id=eq.' + e.id, { method: 'PATCH', body: JSON.stringify({ attempts: e.attempts + 1, error: String(err).slice(0, 300) }) });
    }
  }
  // 2. Each team lead's morning summary
  for (const o of members.filter((m: any) => m.role === 'owner' && m.emails_on && m.email)) {
    const now = localNow(o.timezone);
    if (now.hour !== o.email_hour) continue;
    const st = (await (await rest('email_state?select=last_daily&team_id=eq.' + o.team_id)).json())[0] || { last_daily: {} };
    if ((st.last_daily || {})[o.user_id] === now.day) continue;
    const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
    const log = await (await rest('owner_log?select=text,kind,at&team_id=eq.' + o.team_id + '&at=gte.' + since + '&order=at')).json();
    const review = await (await rest('tasks?select=id,title,reward,assignee&team_id=eq.' + o.team_id + '&status=eq.review')).json();
    const cash = await (await rest('cashouts?select=user_name,amount,iron,crystal,gold&team_id=eq.' + o.team_id + '&status=eq.asked')).json();
    const sugg = await (await rest('suggestions?select=id&team_id=eq.' + o.team_id + '&status=eq.open')).json();
    const name = (uid: string) => (members.find((m: any) => m.team_id === o.team_id && m.user_id === uid) || {}).name || 'someone';
    const mail = daily({ owner: String(o.name || '').split(' ')[0], project: (teams.find((t: any) => t.id === o.team_id) || {}).name,
      yesterday: log.filter((x: any) => !['viewer'].includes(x.kind)).map((x: any) => x.text), review: review.map((r: any) => ({ id: r.id, title: r.title, who: name(r.assignee), reward: r.reward })),
      payouts: cash.map((c: any) => ({ who: c.user_name, amount: c.amount, detail: [c.iron && c.iron + ' Iron', c.crystal && c.crystal + ' Crystal', c.gold && c.gold + ' Gold'].filter(Boolean).join(', ') })), suggestions: sugg.length, appUrl: APP });
    try { if (mail) { await send(o.email, mail); out.daily++; } } catch { out.failed++; continue; }
    await rest('email_state?team_id=eq.' + o.team_id, { method: 'PATCH', body: JSON.stringify({ last_daily: { ...(st.last_daily || {}), [o.user_id]: now.day } }) });
  }
  return json({ ok: true, ...out });
});
