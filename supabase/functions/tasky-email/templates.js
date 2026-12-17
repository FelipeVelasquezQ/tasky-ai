// Tasky email templates. Dependency-free JavaScript, used by the edge function (Deno, index.ts) and by tests (Node).
// Each email only carries its recipient's own data (the team lead's summary is about their own team).

const esc = (s) => String(s == null ? '' : s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const money = (n) => '$' + Number(n || 0).toLocaleString('en-US');

// The header shows the brand mark as an image published next to the app (assets/icons, copied by scripts/build-web.mjs).
// When the email client blocks images, its alt text reads "Tasky".
const brand = (appUrl) => appUrl
  ? `<img src="${esc(String(appUrl).replace(/\/?$/, '/') + 'email-mark.png')}" alt="Tasky" width="76" height="28" style="display:block;margin:0 0 8px;border:0;font-weight:700;font-size:16px;color:#17142B">`
  : '<p style="margin:0 0 4px;font-weight:700;font-size:13px;color:#5A5578">Tasky</p>';

function layout({ title, lines, button, appUrl, footer }) {
  const body = lines.map((l) => (l.quote ? `<p style="margin:0 0 12px;padding:10px 12px;border-left:4px solid #FFD23F;background:#FFF8E1;color:#17142B">“${esc(l.quote)}”</p>`
    : l.list ? `<ul style="margin:0 0 12px;padding-left:18px">${l.list.map((x) => `<li style="margin:2px 0">${esc(x)}</li>`).join('')}</ul>`
    : l.head ? `<p style="margin:14px 0 4px;font-weight:700">${esc(l.head)}</p>`
    : `<p style="margin:0 0 12px">${esc(l.text)}</p>`)).join('');
  const html = `<!doctype html><html><body style="margin:0;padding:24px;background:#F4F1FF;font-family:Arial,Helvetica,sans-serif;color:#17142B">
<div style="max-width:560px;margin:0 auto;background:#FFFDF5;border-radius:16px;padding:24px;border:2px solid #17142B">
${brand(appUrl)}
<h1 style="margin:0 0 14px;font-size:22px">${esc(title)}</h1>${body}
${button ? `<p style="margin:18px 0 0"><a href="${esc(appUrl)}" style="display:inline-block;padding:12px 18px;border-radius:12px;background:#FFD23F;color:#17142B;font-weight:700;text-decoration:none;border:2px solid #17142B">${esc(button)}</a></p>` : ''}
<p style="margin:18px 0 0;font-size:12px;color:#5A5578">${esc(footer)}</p></div></body></html>`;
  const text = [title, '', ...lines.map((l) => (l.quote ? '"' + l.quote + '"' : l.list ? l.list.map((x) => '- ' + x).join('\n') : l.head ? '\n' + l.head : l.text)), '', button ? button + ': ' + appUrl : '', '', footer].join('\n');
  return { html, text };
}

const FOOT_MEMBER = 'You get an email when a task is approved, when the team lead asks you to check something and when a payout is sent. Turn emails off in Tasky, Settings.';

// An instant email for a member. kind: approved | check | rejected | suggestion | paid_out | bonus.
// data: { task, title, reward, note, from }; ctx: { name, owner, appUrl }
export function render(kind, data = {}, ctx = {}) {
  const task = [data.task, data.title].filter(Boolean).join(' ');
  const owner = ctx.owner || 'The team lead', appUrl = ctx.appUrl || 'https://tasky.live/';
  const priced = data.reward ? ' · ' + money(data.reward) : '';
  const M = {
    approved: { subject: task + ' was approved' + (data.reward ? ' · ' + money(data.reward) + ' paid' : ''), title: task + ' was approved',
      lines: [{ text: data.reward ? owner + ' approved it and paid ' + money(data.reward) + ' into your wallet.' : owner + ' approved it.' }], button: 'Open your wallet' },
    check: { subject: task + ' needs one more look', title: owner + ' asked you to check something', lines: [{ text: task + priced + ' when approved' }, ...(data.note ? [{ quote: data.note }] : [])], button: 'Open the task' },
    rejected: { subject: task + ' was not approved', title: task + ' was not approved', lines: [{ text: 'The task is open again for anyone. No payment for this one.' }, ...(data.note ? [{ quote: data.note }] : [])], button: 'Open Tasky' },
    suggestion: { subject: 'Your suggestion became a task', title: 'Your suggestion became a task', lines: [{ text: task + priced }], button: 'Open the task' },
    paid_out: { subject: 'Your cash out was paid', title: 'Your cash out was paid', lines: [{ text: data.note || owner + ' marked your cash out as paid. Check that you received it.' }], button: 'Open your wallet' },
    bonus: { subject: 'You rolled a bonus', title: 'You rolled a bonus', lines: [{ text: (data.note || 'A bonus material') + ' is in your wallet, for 4 approved tasks.' }], button: 'Open your wallet' },
  }[kind];
  if (!M) return null;
  return { subject: 'Tasky · ' + M.subject, ...layout({ title: M.title, lines: M.lines, button: M.button, appUrl, footer: FOOT_MEMBER }) };
}

// The team lead's morning summary: what happened yesterday and what is waiting. Nothing to say: no email (null).
// d: { owner, project, yesterday: [text], review: [{ id, title, who, reward }], payouts: [{ who, amount, detail }], suggestions: n, appUrl }
export function daily(d = {}) {
  const review = d.review || [], payouts = d.payouts || [], yesterday = d.yesterday || [];
  if (!review.length && !payouts.length && !yesterday.length && !d.suggestions) return null;
  const parts = [];
  if (review.length) parts.push(review.length + (review.length === 1 ? ' task' : ' tasks') + ' to review');
  if (payouts.length) parts.push(payouts.length + (payouts.length === 1 ? ' payout' : ' payouts') + ' to send');
  const lines = [{ text: 'Here is what happened in ' + (d.project || 'your team') + ' yesterday.' }];
  if (yesterday.length) lines.push({ list: yesterday.slice(0, 12) });
  if (review.length) lines.push({ head: review.length + (review.length === 1 ? ' task waits' : ' tasks wait') + ' for your review' }, { list: review.slice(0, 10).map((r) => r.id + ' ' + r.title + ' · ' + r.who + (r.reward ? ' · ' + money(r.reward) : '')) });
  if (payouts.length) lines.push({ head: payouts.length + (payouts.length === 1 ? ' payout' : ' payouts') + ' to send' }, { list: payouts.map((p) => p.who + ' cashed out ' + money(p.amount) + (p.detail ? ' (' + p.detail + ')' : '')) });
  if (d.suggestions) lines.push({ text: 'Also ' + d.suggestions + (d.suggestions === 1 ? ' new suggestion.' : ' new suggestions.') });
  return { subject: 'Tasky · ' + (parts.join(', ') || 'Yesterday in ' + (d.project || 'your team')), ...layout({ title: 'Good morning, ' + (d.owner || 'there'), lines, button: review.length ? 'Open the review queue' : 'Open Tasky', appUrl: d.appUrl || 'https://tasky.live/',
    footer: 'Sent every morning when there is something for you. Change the hour or turn it off in Tasky, Settings.' }) };
}
