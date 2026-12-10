// One shell word for any text: single-quoted, with each `'` closed, escaped and reopened. Inside
// single quotes a POSIX shell expands nothing.
export const shellQuote = (text: string) => `'${text.replaceAll("'", `'\\''`)}'`;

// A chat request to this Mac's local API that works as copied. The address and model come from
// the runtime, so both are quoted; the key stays a placeholder, never a revealed key.
export function curlExample(baseURL: string | undefined, model: string) {
  const url = `${baseURL || 'http://127.0.0.1:8000/v1'}/chat/completions`;
  const body = JSON.stringify({ model, messages: [{ role: 'user', content: 'Hello' }] });
  return [
    `curl ${shellQuote(url)}`,
    `  -H ${shellQuote('Authorization: Bearer <your-local-api-key>')}`,
    `  -H ${shellQuote('Content-Type: application/json')}`,
    `  -d ${shellQuote(body)}`,
  ].join(' \\\n');
}
