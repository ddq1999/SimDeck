// Run from the repository root with Node and jsdom installed. No external requests.
const { JSDOM } = require('jsdom');
const assert = require('node:assert/strict');
const src = require('fs').readFileSync(
  'SimDeck/Features/Gateway/LocalGatewayWebConsole.swift',
  'utf8',
);
const html = src
  .split('#"""')[1]
  .split('"""#')[0]
  .replace(
    '  applyTheme();\n  applyMaskBtn();\n  syncPollSelectors();',
    '  window.testAPI = {STATE, renderSMS, renderTab, runAction, updateSMSSegHint, openNewSMSModal,closeModal,validNumber,renderCalls};',
  );
const dom = new JSDOM(html, {
  url: 'http://localhost/',
  runScripts: 'dangerously',
  pretendToBeVisual: true,
  beforeParse(w) {
    w.matchMedia = () => ({ matches: true, addEventListener() {} });
  },
});
const w = dom.window,
  d = w.document;
const {
  STATE: s,
  renderSMS,
  renderTab,
  runAction,
  updateSMSSegHint,
  openNewSMSModal,
  closeModal,
  validNumber,
  renderCalls,
} = w.testAPI;
const $ = (id) => d.getElementById(id),
  action = (id) => d.querySelector('[data-action="' + id + '"]');
function type(text, id = 'smsReplyInput') {
  const el = $(id);
  el.value = text;
  el.dispatchEvent(new w.Event('input', { bubbles: true }));
}
const conv = (line, peer = '111') => ({
  id: line,
  peer,
  line_id: line,
  conversation_id: peer + line,
  body: 'message',
  timestamp: 1000,
  unread: true,
});
s.tab = 'sms';
s.token = 'mock';
s.pollMs = 0;
s.snap = {
  status: { sms_line_id: 'one', vowifi_online: true, allow_write: true },
  messages: [conv('one'), conv('two')],
};
let calls = [],
  reply,
  allow = true;
w.confirm = () => allow;
w.fetch = async (url, opts) => {
  if (opts.method === 'GET')
    return { ok: true, status: 200, text: async () => JSON.stringify(s.snap) };
  calls.push(JSON.parse(opts.body));
  return await new Promise((resolve) => {
    reply = (id) =>
      resolve({
        ok: !!id,
        status: id ? 200 : 502,
        text: async () =>
          JSON.stringify(
            id ? { ok: true, conversation_id: id } : { error: 'failed' },
          ),
      });
  });
};
const select = (i) =>
  runAction(
    d.querySelectorAll('[data-action="select-peer"]')[i],
    'select-peer',
  );
const send = () => runAction(action('send-reply'), 'send-reply');
(async () => {
  renderSMS(false);
  assert.equal(d.querySelectorAll('.conv-item').length, 2);
  type('  first  ');
  await select(1);
  assert.equal($('smsReplyInput').value, '');
  type('second');
  await select(0);
  assert.equal($('smsReplyInput').value, '  first  ');
  let wait = send();
  assert.match(calls[0].request_id, /^[0-9a-f-]{36}$/);
  await select(1);
  await select(0);
  assert.ok(action('send-reply').disabled);
  await send();
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0], {
    request_id: calls[0].request_id,
    to: '111',
    text: '  first  ',
    expected_line_id: 'one',
  });
  reply(null);
  await wait;
  assert.equal($('smsReplyInput').value, '  first  ');
  wait = send();
  type('next');
  reply('111one');
  await wait;
  renderSMS(true);
  assert.equal($('smsReplyInput').value, 'next');
  await select(1);
  allow = false;
  await send();
  assert.equal(calls.length, 2);
  assert.equal($('smsReplyInput').value, 'second');
  allow = true;
  wait = send();
  reply('111one');
  await wait;
  renderSMS(true);
  assert.equal(s.selectedConversation, '111one');
  assert.equal($('smsReplyInput').value, 'next');
  for (const [text, n] of [
    ['A'.repeat(1224), 8],
    ['A'.repeat(1225), 9],
    ['中'.repeat(536), 8],
    ['中'.repeat(537), 9],
    ['^'.repeat(81), 2],
    ['😀'.repeat(36), 2],
  ]) {
    updateSMSSegHint(text);
    assert.ok($('smsSegHint').textContent.includes(n + '/8'));
  }
  renderSMS(false);
  $('smsReplyInput').focus();
  s.snap.status.allow_write = false;
  renderTab(true);
  assert.ok(action('send-reply').disabled);
  assert.ok($('smsReplyInput').disabled);
  s.snap.status.allow_write = true;
  s.snap.status.vowifi_online = false;
  renderTab(true);
  assert.ok(action('send-reply').disabled);
  s.snap.status.vowifi_online = true;
  renderTab(true);
  assert.ok(!action('send-reply').disabled);
  type('中'.repeat(537));
  assert.ok(action('send-reply').disabled);
  type('next');
  openNewSMSModal();
  type('222', 'newSmsTo');
  type('draft', 'newSmsBody');
  closeModal(true);
  openNewSMSModal();
  assert.equal($('newSmsTo').value, '222');
  assert.equal($('newSmsBody').value, 'draft');
  type('222', 'newSmsTo');
  type('  new  ', 'newSmsBody');
  wait = runAction(action('submit-new-sms'), 'submit-new-sms');
  s.snap.messages.unshift(conv('one', '222'));
  reply('222one');
  await wait;
  renderTab(true);
  assert.equal(s.selectedConversation, '222one');
  assert.equal($('smsReplyInput').value, '');
  assert.equal(s.smsDrafts['111one'], 'next');
  openNewSMSModal();
  type('333', 'newSmsTo');
  type('msg', 'newSmsBody');
  wait = runAction(action('submit-new-sms'), 'submit-new-sms');
  type('new draft', 'newSmsBody');
  reply('333one');
  await wait;
  assert.equal($('newSmsBody').value, 'new draft');
  assert.equal(s.activeModal, 'new-sms');
  assert.equal(action('submit-new-sms').disabled, false);
  assert.equal(validNumber('123ext45', true), false);
  assert.equal(validNumber('+44 (20) 123', true), true);
  assert.equal(validNumber('*123#', true), true);
  assert.equal(validNumber('++12', true), false);
  console.log(
    'PASS gateway SMS conversation, draft, line, error, pending edits, segment boundaries and new-message checks',
  );
})()
  .catch((e) => {
    console.error(e);
    process.exitCode = 1;
  })
  .finally(() => w.close());
