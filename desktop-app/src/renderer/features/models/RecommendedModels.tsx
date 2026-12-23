import { useEffect, useRef, useState } from 'react';
import { Check, Download, Sparkles } from 'lucide-react';
import type { NativeModel, Snapshot } from '../../../shared/contracts';
import { Button } from '../../components/UI';
import { gigabytes } from '../../models/facts';
import { money, plural } from '../../format';
import type { AutopilotAction } from '../../../shared/autopilot';
import { recommendedStart, type ChipEarning } from './recommendations';
import type { ModelActions } from './useModelActions';
import styles from './recommendations.module.css';

const needed = 'Needed by the network';

export function RecommendedModels({
  snapshot,
  models,
  earnings,
  perChip = null,
  suggested = [],
  chipAverages = null,
  actions,
  setup,
  busy,
  onStart,
}: {
  snapshot: Snapshot;
  models: NativeModel[];
  earnings: ReadonlyMap<string, bigint> | null;
  // What Macs with this Mac's chip earned per model; preferred over network totals when present.
  perChip?: ReadonlyMap<string, ChipEarning> | null;
  // Models the network needs on Macs like this one (`suggestedModels`), never chosen for the
  // owner, and what Macs with this chip earned from each model.
  suggested?: NativeModel[];
  chipAverages?: ReadonlyMap<string, ChipEarning> | null;
  actions?: ModelActions;
  setup: boolean;
  busy: boolean;
  onStart?: (action: AutopilotAction) => void;
}) {
  const [selection, setSelection] = useState<string[]>(models.map((model) => model.id));
  // Ticked by the owner among the suggested ones. Kept apart from the default selection, so a top
  // earner that a new ranking turns into a suggestion is not left ticked there.
  const [picked, setPicked] = useState<string[]>([]);
  const edited = useRef(false);
  const signature = models.map((model) => model.id).join('|');
  useEffect(() => {
    if (!edited.current) setSelection(models.map((model) => model.id));
  }, [signature]);
  const isChosen = (model: NativeModel) =>
    picked.includes(model.id) || (models.includes(model) && selection.includes(model.id));
  const toggle = (model: NativeModel) => {
    const without = (ids: string[]) => ids.filter((id) => id !== model.id);
    const top = models.includes(model),
      add = !isChosen(model);
    if (top) edited.current = true;
    setSelection((ids) => (add && top ? [...without(ids), model.id] : without(ids)));
    setPicked((ids) => (add && !top ? [...without(ids), model.id] : without(ids)));
  };
  const chosen = [...models, ...suggested].filter(isChosen);
  const missing = chosen.filter((model) => !model.downloaded);
  if (!models.length && (setup || !suggested.length))
    return setup ? (
      <div className={styles.empty}>
        <Sparkles size={16} />
        <span>
          {earnings
            ? 'No earning recommendations yet. Choose a model below.'
            : 'Network recommendations are unavailable. Browse models to get started.'}
        </span>
      </div>
    ) : null;
  const card = (model: NativeModel, earned: string, tag?: string) => (
    <article key={model.id}>
      {setup && (
        <input
          type="checkbox"
          checked={isChosen(model)}
          aria-label={`Choose ${model.display_name}`}
          disabled={busy}
          onChange={() => toggle(model)}
        />
      )}
      <div>
        <strong>{model.display_name}</strong>
        <span>{earned}</span>
        <small>
          {model.downloaded ? 'Ready on this Mac' : `${gigabytes(model.size_gb)} download`}
          {tag && ` · ${tag}`}
        </small>
      </div>
      {!setup && !model.downloaded && (
        <Button
          disabled={busy}
          onClick={() => void actions?.join(model)}
          aria-label={`Download ${models.includes(model) ? 'recommended ' : ''}${model.display_name}`}
        >
          <Download size={14} />
        </Button>
      )}
      {model.downloaded && <Check size={15} className={styles.ready} />}
    </article>
  );
  return (
    <section
      className={styles.section}
      aria-label={models.length ? 'Recommended for your Mac' : needed}
    >
      {models.length > 0 && (
        <>
          <header>
            <div>
              <h3>Recommended for your Mac</h3>
              <small>
                {perChip
                  ? `Top earning on ${snapshot.machine.chip} Macs · network · 24 hours`
                  : 'Top earning compatible models · network · 7 days'}
              </small>
            </div>
            {setup && (
              <Button
                variant="primary"
                disabled={busy || !chosen.length}
                onClick={() =>
                  onStart
                    ? onStart(recommendedStart(snapshot, chosen))
                    : void actions?.policy(
                        recommendedStart(snapshot, chosen),
                        missing.length ? 'Downloading…' : 'Starting…',
                      )
                }
              >
                {!snapshot.linked
                  ? 'Link this Mac & start Autopilot'
                  : missing.length
                    ? 'Download & start Autopilot'
                    : 'Start Autopilot'}
              </Button>
            )}
          </header>
          <div className={styles.grid}>
            {models.map((model) =>
              card(
                model,
                perChip
                  ? `${money(String(perChip.get(model.id)?.median ?? 0n))} a day typical · ${money(String(perChip.get(model.id)?.mean ?? 0n))} average`
                  : `${money(String(earnings?.get(model.id) ?? 0n))} network earnings`,
                model.suggested ? needed : undefined,
              ),
            )}
          </div>
        </>
      )}
      {suggested.length > 0 && (
        <div className={styles.needed} role="group" aria-label={needed}>
          <h3>{needed}</h3>
          <small>
            {suggested.length === 1
              ? 'Too few Macs like yours serve this model. It can earn less than the top earning models.'
              : 'Too few Macs like yours serve these models. They can earn less than the top earning models.'}
          </small>
          <div className={styles.grid}>
            {suggested.map((model) => {
              const earned = chipAverages?.get(model.id);
              return card(
                model,
                earned
                  ? `${money(String(earned.mean))} a day average on ${snapshot.machine.chip} Macs`
                  : `No earnings figure yet for ${snapshot.machine.chip} Macs`,
              );
            })}
          </div>
        </div>
      )}
      {setup && (
        <footer>
          {missing.length
            ? `${plural(missing.length, 'download')} · ${gigabytes(missing.reduce((total, model) => total + model.size_gb, 0))} total`
            : 'No downloads needed'}
        </footer>
      )}
    </section>
  );
}
