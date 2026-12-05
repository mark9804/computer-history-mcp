import test from 'node:test';
import assert from 'node:assert/strict';
import { cases } from '../../fixtures/contract/cases.ts';
import { messages } from '../../fixtures/contract/examples.ts';
import { inputActivity } from '../../fixtures/contract/input-activity.ts';
import { menuAction } from '../../fixtures/contract/menu-action.ts';
import { inputTextObservation, selectionObservation, surfaceObservation } from '../../fixtures/contract/multi-source.ts';
import { decodeFrame, encodeFrame, FrameDecoder, ProtocolError, validateMessage } from '../../src/shared/protocol/validate.ts';

for (const fixture of cases) test(fixture.name, () => {
  if (fixture.valid) {
    const value = validateMessage(fixture.value);
    assert.equal(value, fixture.value);
    assert.deepEqual(decodeFrame(encodeFrame(value)), fixture.value);
  } else {
    assert.throws(() => validateMessage(fixture.value), ProtocolError);
  }
});
test('UTF8 frame roundtrip and fragmented NDJSON', () => {
  const allChannels = [...messages, inputActivity(), menuAction(), inputTextObservation(), selectionObservation(), surfaceObservation()];
  const data = Buffer.concat(allChannels.map(message => Buffer.from(encodeFrame(message))));
  const decoder = new FrameDecoder();
  const output = [];
  for (let start = 0; start < data.length; start += 7) output.push(...decoder.push(data.subarray(start, start + 7)));
  decoder.finish(); assert.deepEqual(output, allChannels);
});
test('invalid UTF8 and JSON errors do not echo content', () => {
  for (const bytes of [new Uint8Array([0xff]), Buffer.from('{"secret":"synthetic-sensitive"')]) {
    assert.throws(() => decodeFrame(bytes), error => error instanceof ProtocolError && error.message === 'invalid-message');
  }
});
test('hard frame budget and truncated stream fail closed', () => {
  assert.throws(() => decodeFrame(new Uint8Array(65537)), /frame-too-large/);
  const decoder = new FrameDecoder(); decoder.push(Buffer.from('{')); assert.throws(() => decoder.finish(), /invalid-message/);
});
test('lone surrogate and runtime non-JSON prototypes rejected', () => {
  assert.throws(() => validateMessage({ ...messages[0], instanceId: '\ud800' }), /invalid-message/);
  const value = Object.create(messages[0]!); assert.throws(() => validateMessage(value), /invalid-message/);
});
test('trustedJson fast path matches strict validation and enforces security invariants', () => {
  for (const fixture of cases) {
    // Only test JSON-representable fixtures (skip symbols/getters/custom prototypes tested separately).
    let roundtripped: unknown;
    try {
      const json = JSON.stringify(fixture.value);
      if (json === undefined) continue;
      roundtripped = JSON.parse(json);
    } catch {
      continue;
    }
    if (fixture.valid) {
      assert.deepEqual(validateMessage(roundtripped, { trustedJson: true }), fixture.value);
    } else if (fixture.name !== 'getter-property' && fixture.name !== 'symbol-key' && fixture.name !== 'non-enumerable' && fixture.name !== 'sparse-array' && fixture.name !== 'custom-prototype') {
      // Compare against strict validateMessage on the same JSON-roundtripped value so JSON-lossy
      // mutations (e.g. NaN -> null) still match strict semantics identically.
      let strictOk = true;
      try { validateMessage(roundtripped); } catch { strictOk = false; }
      let trustedOk = true;
      try { validateMessage(roundtripped, { trustedJson: true }); } catch { trustedOk = false; }
      assert.equal(trustedOk, strictOk, `mismatch on ${fixture.name}`);
    }
  }

  // Reject literal "__proto__" key produced by JSON.parse.
  const withProto = JSON.parse(JSON.stringify(messages[0]).replace(/^\{/, '{"__proto__":{"polluted":true},'));
  assert.throws(() => validateMessage(withProto, { trustedJson: true }), /invalid-message/);

  // Reject unsupported protocolVersion and lone surrogates under trustedJson.
  const badVersion = JSON.parse(JSON.stringify({ ...messages[0], protocolVersion: 2 }));
  assert.throws(() => validateMessage(badVersion, { trustedJson: true }), /unsupported-version/);
  const badSurrogate = JSON.parse(JSON.stringify({ ...messages[0], instanceId: '\ud800' }));
  assert.throws(() => validateMessage(badSurrogate, { trustedJson: true }), /invalid-message/);

  // Reject custom prototypes even when trustedJson is passed.
  assert.throws(() => validateMessage(Object.create(messages[0]!), { trustedJson: true }), /invalid-message/);

  // Strict default (trustedJson=false) must still reject getters (without evaluating them),
  // including discriminator keys, symbols, non-enumerable keys, and sparse arrays.
  let getterEvaluated = false;
  const getterObj = { ...messages[0] };
  Object.defineProperty(getterObj, 'instanceId', {
    enumerable: true,
    get: () => {
      getterEvaluated = true;
      return 'inst-1';
    },
  });
  assert.throws(() => validateMessage(getterObj), /invalid-message/);
  assert.equal(getterEvaluated, false);

  const discGetterObj = { ...messages[0] };
  Object.defineProperty(discGetterObj, 'type', {
    enumerable: true,
    get: () => {
      getterEvaluated = true;
      return 'hello';
    },
  });
  assert.throws(() => validateMessage(discGetterObj), /invalid-message/);
  assert.equal(getterEvaluated, false);

  const payloadGetterObs = structuredClone(surfaceObservation());
  Object.defineProperty(payloadGetterObs.payload, 'kind', {
    enumerable: true,
    get: () => {
      getterEvaluated = true;
      return 'surface.snapshot';
    },
  });
  assert.throws(() => validateMessage(payloadGetterObs), /invalid-message/);
  assert.equal(getterEvaluated, false);

  const symObj = { ...messages[0], [Symbol('x')]: 1 };
  assert.throws(() => validateMessage(symObj), /invalid-message/);

  const nonEnumObj = { ...messages[0] };
  Object.defineProperty(nonEnumObj, 'hidden', { enumerable: false, value: 1 });
  assert.throws(() => validateMessage(nonEnumObj), /invalid-message/);

  const sparseSurf = structuredClone(surfaceObservation());
  if (sparseSurf.payload.kind === 'surface.snapshot') {
    const sparseNodes = new Array(2);
    sparseNodes[0] = sparseSurf.payload.nodes[0];
    sparseSurf.payload.nodes = sparseNodes;
  }
  assert.throws(() => validateMessage(sparseSurf), /invalid-message/);

  // Surface ancestry cycle and dangling parentId rejection (O(N) memoized cycle detector).
  const cyclicSurf = structuredClone(surfaceObservation());
  if (cyclicSurf.payload.kind === 'surface.snapshot') {
    const t = cyclicSurf.payload.captureStartMs;
    cyclicSurf.payload.nodes = [
      { id: 'c', parentId: 'a', role: 'text', text: 'leaf', observedAtMs: t },
      { id: 'a', parentId: 'b', role: 'container', observedAtMs: t },
      { id: 'b', parentId: 'a', role: 'container', observedAtMs: t },
    ];
  }
  assert.throws(() => validateMessage(JSON.parse(JSON.stringify(cyclicSurf)), { trustedJson: true }), /invalid-message/);

  const danglingSurf = structuredClone(surfaceObservation());
  if (danglingSurf.payload.kind === 'surface.snapshot') {
    const t = danglingSurf.payload.captureStartMs;
    danglingSurf.payload.nodes = [
      { id: 'a', parentId: 'missing-parent', role: 'text', text: 'orphan', observedAtMs: t },
    ];
  }
  assert.throws(() => validateMessage(JSON.parse(JSON.stringify(danglingSurf)), { trustedJson: true }), /invalid-message/);
});
