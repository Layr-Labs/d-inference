import { Check, Copy } from 'lucide-react';
import { Button } from '../../components/UI';
import { curlExample } from './curl';
import type { Copier } from './useCopy';

// A curl request that works as copied (`curlExample`): the key stays a placeholder, never a revealed key.
export function RequestExample({
  baseURL,
  model,
  copier,
}: {
  baseURL?: string;
  model: string;
  copier: Copier;
}) {
  const { copied, copy } = copier;
  // The address and model come from the runtime, so `curlExample` shell-quotes both.
  const curl = curlExample(baseURL, model);
  return (
    <section className="section">
      <div className="section-title">
        <h2>Make a request</h2>
        <Button disabled={!baseURL} onClick={() => void copy(curl, 'example')}>
          {copied === 'example' ? <Check size={15} /> : <Copy size={15} />}{' '}
          {copied === 'example' ? 'Copied' : 'Copy example'}
        </Button>
      </div>
      <pre className="code-block">{curl}</pre>
    </section>
  );
}
