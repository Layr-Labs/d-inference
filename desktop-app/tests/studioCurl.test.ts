import { execFileSync } from 'node:child_process';
import { expect, it } from 'vitest';
import { curlExample, shellQuote } from '../src/renderer/features/studio/curl';

// The words a POSIX shell passes to `curl` for a copied command, with `curl` standing in to
// print them instead of making a request.
function curlWords(command: string): string[] {
  const script = `curl() { "$NODE" -e 'process.stdout.write(JSON.stringify(process.argv.slice(1)))' -- "$@"; }\n${command}`;
  return JSON.parse(
    execFileSync('/bin/sh', ['-c', script], {
      env: { NODE: process.execPath, HOME: '/home/nobody' },
      encoding: 'utf8',
    }),
  );
}

// Model names and addresses come from the runtime; these hold characters a shell treats specially.
const awkward = [
  'gemma-4-26b',
  '',
  "owner's model",
  'a "quoted" model',
  '$HOME and ${HOME}',
  'back\\slash; semi & amp | pipe * star ? mark ! bang # hash ~tilde',
  'line one\nline two',
  "''''",
];

it('quotes any text as one shell word that the shell passes on unchanged', () => {
  for (const text of awkward) expect(curlWords(`curl ${shellQuote(text)}`)).toEqual([text]);
});

it('builds a cURL request whose address and JSON body reach curl exactly as written', () => {
  for (const model of awkward) {
    const base = `http://127.0.0.1:8000/v1?for=${model}`;
    expect(curlWords(curlExample(base, model))).toEqual([
      `${base}/chat/completions`,
      '-H',
      'Authorization: Bearer <your-local-api-key>',
      '-H',
      'Content-Type: application/json',
      '-d',
      JSON.stringify({ model, messages: [{ role: 'user', content: 'Hello' }] }),
    ]);
  }
});

it('falls back to the default local address and keeps the example’s layout', () => {
  expect(curlExample(undefined, 'gemma-4-26b')).toBe(
    [
      "curl 'http://127.0.0.1:8000/v1/chat/completions' \\",
      "  -H 'Authorization: Bearer <your-local-api-key>' \\",
      "  -H 'Content-Type: application/json' \\",
      `  -d '{"model":"gemma-4-26b","messages":[{"role":"user","content":"Hello"}]}'`,
    ].join('\n'),
  );
});
