import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { watch } from './browser.mjs';

const fixture = { origin: 'http://localhost:3333', key: 'agent:main:fixture', prompt: 'send the two files',
  bad: 'held.pdf', good: 'export.pdf', caption: 'Pickup' };
const run = 'test-run';
const message = { role: 'assistant', __openclaw: { runId: run }, content: [
  { type: 'text', text: fixture.caption },
  { type: 'attachment_error', attachment: { label: fixture.bad, code: 'delivery-failed', reason: 'hardlink' } },
  { type: 'attachment', attachment: { label: fixture.good, kind: 'document', url: '/fixture' } },
] };
function probe() {
  const page = new EventEmitter(), socket = new EventEmitter();
  socket.url = () => 'ws://localhost:3333';
  const observed = watch(page, fixture, true, true, {});
  page.emit('websocket', socket);
  const send = frame => socket.emit('framesent', { payload: JSON.stringify(frame) });
  const recv = frame => socket.emit('framereceived', { payload: JSON.stringify(frame) });
  const push = (event, payload) => recv({ type: 'event', event, payload: { sessionKey: fixture.key, runId: run, ...payload } });
  send({ type: 'req', method: 'chat.send', id: 'send', params: { sessionKey: fixture.key, message: fixture.prompt, idempotencyKey: run } });
  recv({ type: 'res', id: 'send', ok: true, payload: { runId: run, status: 'started' } });
  assert.equal(observed.ack, true);
  return { observed, send, recv, push };
}
for (const rowFirst of [true, false]) {
  const { observed, push } = probe();
  const row = () => push('session.message', { message });
  if (rowFirst) { row(); assert.equal(observed.final, false); }
  push('chat', { state: 'final' });
  if (!rowFirst) { assert.equal(observed.cards, false); row(); }
  assert.ok(observed.final && observed.cards && !observed.invalid);
}
{
  const { observed, push, recv, send } = probe();
  push('chat', { state: 'final' });
  push('session.message', { sessionKey: 'wrong', message });
  push('session.message', { runId: 'wrong', message });
  push('session.message', { message: { ...message, __openclaw: { runId: 'wrong' } } });
  push('session.message', { runId: undefined, message: { ...message, __openclaw: {} } });
  push('session.message', { message: { ...message, content: message.content.slice(1) } });
  const history = { type: 'res', ok: true, id: 'history', payload: { sessionKey: fixture.key, messages: [message] } };
  recv(history); assert.equal(observed.cards, false);
  send({ type: 'req', id: 'history', method: 'chat.history', params: { sessionKey: fixture.key } });
  recv(history); assert.ok(observed.final && observed.cards && !observed.invalid);
}
{
  const { observed, push } = probe();
  push('chat', { state: 'final', message });
  assert.ok(observed.final && observed.cards && !observed.invalid);
}
console.log('PASS observer: terminal and structured row must independently match the admitted turn');
