// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import '@testing-library/jest-dom/vitest';
import type { NativeModel, NetworkData } from '../src/shared/contracts';
import {
  chipEarnings,
  chipRanking,
  networkEarnings,
  recommendedModels,
  suggestedModels,
} from '../src/renderer/features/models/recommendations';
import { Models } from '../src/renderer/features/models/Models';
import { RecommendedModels } from '../src/renderer/features/models/RecommendedModels';
import { StartServing } from '../src/renderer/components/onboarding/StartServing';
import { backendWith } from './onboardingFixtures';
import { poolModels, poolSnapshot } from './modelsFixtures';
import { chipNetwork, mapModels, uncoveredChipNetwork } from './chipNetworkFixture';

vi.mock('../src/renderer/useBackend', () => ({ isPreview: false, api: undefined }));
afterEach(cleanup);

const inkling: NativeModel = {
  id: 'inkling-2-mini',
  display_name: 'Inkling 2 Mini',
  size_gb: 20.2,
  downloaded: false,
  serving: false,
  loaded: false,
  eligible: true,
  suggested: true,
};
const withInkling = [...poolModels, inkling];
// Macs with this chip earned a little from Inkling, the typical one nothing.
const paying = (network: NetworkData = chipNetwork()): NetworkData => ({
  model_earnings: {
    ...network.model_earnings!,
    models: [
      ...network.model_earnings!.models,
      {
        id: inkling.id,
        earnings_micro_usd: '60000',
        by_chip: [
          {
            chip: 'Apple M4 Max',
            machines: 17,
            median_micro_usd_per_machine_day: '0',
            mean_micro_usd_per_machine_day: '2000',
          },
        ],
      },
    ],
  },
});
const suggest = (models: NativeModel[], network: NetworkData) => {
  const averages = chipEarnings(network, 'Apple M4 Max'),
    totals = networkEarnings(network);
  const top = recommendedModels(models, totals, chipRanking(models, averages));
  return suggestedModels(models, totals, averages, top).map((model) => model.id);
};
const firstUse = (models = withInkling) =>
  poolSnapshot(
    { enabled: false, configured: false, selected: [], pinned: [], phase: undefined },
    { models },
  );
const needed = () => screen.getByRole('group', { name: 'Needed by the network' });

describe('models the network needs on Macs like this one', () => {
  it('are none without the catalog asking, and never one this Mac cannot serve', () => {
    expect(suggest(poolModels, chipNetwork())).toEqual([]);
    expect(suggest(withInkling, paying())).toEqual([inkling.id]);
    for (const patch of [{ suggested: false }, { eligible: false }, { network: false }])
      expect(suggest([...poolModels, { ...inkling, ...patch }], paying())).toEqual([]);
  });

  it('are not repeated beside the top earners, and wait for earnings to show', () => {
    const asked = poolModels.map((model) => ({ ...model, suggested: true }));
    expect(suggest(asked, chipNetwork())).toEqual(['qwen-3.6-35b']);
    expect(suggestedModels(withInkling, null, null, [])).toEqual([]);
  });

  it('come best paid first, at most three', () => {
    const many = ['a', 'b', 'c', 'd'].map((id) => ({ ...inkling, id, display_name: id }));
    const averages = new Map([['c', { median: 0n, mean: 5n }]]);
    expect(suggestedModels(many, new Map(), averages, []).map((model) => model.id)).toEqual([
      'c',
      'a',
      'b',
    ]);
  });
});

describe('the setup screen', () => {
  const setup = (network: NetworkData, models = withInkling) => {
    const snapshot = firstUse(models);
    render(
      <StartServing
        backend={backendWith(snapshot, { network })}
        snapshot={snapshot}
        link={vi.fn()}
        done={vi.fn()}
      />,
    );
  };

  it('shows a needed model with what it earns, not ticked, below the ticked top earners', () => {
    setup(
      mapModels(paying(), (model) =>
        model.id === inkling.id
          ? {
              ...model,
              by_chip: model.by_chip!.map((entry) => ({
                ...entry,
                mean_micro_usd_per_machine_day: '176470',
              })),
            }
          : model.id === 'gemma-4-26b'
            ? {
                ...model,
                by_chip: model.by_chip!.map((entry) => ({
                  ...entry,
                  median_micro_usd_per_machine_day: '10000',
                })),
              }
            : model,
      ),
    );
    expect(needed()).toHaveTextContent(
      'Too few Macs like yours serve this model. It can earn less than the top earning models.',
    );
    expect(needed()).toHaveTextContent('$0.18 a day average on Apple M4 Max Macs');
    expect(needed()).toHaveTextContent('20.2 GB download');
    const choices = screen.getAllByRole('checkbox');
    expect(choices.map((box) => (box as HTMLInputElement).checked)).toEqual([
      true,
      true,
      true,
      false,
    ]);
    expect(screen.getByRole('region')).toHaveTextContent('No downloads needed');
  });

  it('says so when Macs with this chip have no figure for it', () => {
    setup(chipNetwork());
    expect(needed()).toHaveTextContent('No earnings figure yet for Apple M4 Max Macs');
    cleanup();
    setup(uncoveredChipNetwork());
    expect(needed()).toHaveTextContent('No earnings figure yet for Apple M4 Max Macs');
  });

  it('is the screen of today when the catalog asks for nothing', () => {
    setup(paying(), [...poolModels, { ...inkling, suggested: undefined }]);
    expect(screen.queryByText('Needed by the network')).toBeNull();
    expect(screen.getAllByRole('checkbox')).toHaveLength(3);
  });

  it('marks a top earner that is needed too, once', () => {
    setup(
      chipNetwork(),
      poolModels.map((model) =>
        model.id === 'gpt-oss-20b' ? { ...model, suggested: true } : model,
      ),
    );
    expect(screen.queryByRole('group', { name: 'Needed by the network' })).toBeNull();
    const card = screen.getByText('GPT-OSS 20B').closest('article')!;
    expect(card).toHaveTextContent('Ready on this Mac · Needed by the network');
    expect(within(card).getByRole('checkbox')).toBeChecked();
  });
});

describe('the choice of the owner', () => {
  const view = (models: NativeModel[], suggested: NativeModel[], onStart = vi.fn()) => (
    <RecommendedModels
      snapshot={firstUse()}
      models={models}
      earnings={new Map()}
      suggested={suggested}
      setup
      busy={false}
      onStart={onStart}
    />
  );
  const [gpt, gemma, qwen] = poolModels;
  const box = (name: string) => screen.getByRole('checkbox', { name: `Choose ${name}` });

  it('downloads a needed model only once it is ticked, and starts with the top earner', () => {
    const onStart = vi.fn();
    render(view([gpt], [inkling], onStart));
    fireEvent.click(screen.getByRole('button', { name: 'Start Autopilot' }));
    expect(onStart).toHaveBeenLastCalledWith(
      expect.objectContaining({ models: [gpt.id], downloads: [] }),
    );
    fireEvent.click(box('Inkling 2 Mini'));
    fireEvent.click(screen.getByRole('button', { name: 'Download & start Autopilot' }));
    expect(onStart).toHaveBeenLastCalledWith(
      expect.objectContaining({ models: [gpt.id], downloads: [inkling.id] }),
    );
  });

  it('never leaves a top earner ticked that a new ranking turns into a needed one', () => {
    const asked = { ...qwen, suggested: true };
    const { rerender } = render(view([gpt, asked], []));
    fireEvent.click(box('GPT-OSS 20B'));
    expect(box('Qwen 3.5 9B')).toBeChecked();
    rerender(view([gpt, gemma], [asked]));
    expect(box('Qwen 3.5 9B')).not.toBeChecked();
  });

  it('keeps a needed model that the owner ticked when it becomes a top earner', () => {
    const { rerender } = render(view([gpt], [inkling]));
    fireEvent.click(box('Inkling 2 Mini'));
    rerender(view([inkling], []));
    expect(box('Inkling 2 Mini')).toBeChecked();
    fireEvent.click(box('Inkling 2 Mini'));
    expect(box('Inkling 2 Mini')).not.toBeChecked();
  });
});

describe('the Models screen with Autopilot on', () => {
  it('offers the download alone when the top earners are all on this Mac', () => {
    const snapshot = poolSnapshot({}, { models: withInkling });
    render(<Models backend={backendWith(snapshot, { network: paying() })} />);
    const region = screen.getByRole('region', { name: 'Needed by the network' });
    expect(region).toHaveTextContent('$0.00 a day average on Apple M4 Max Macs');
    expect(region).not.toHaveTextContent('Top earning on');
    expect(within(region).getByRole('button', { name: 'Download Inkling 2 Mini' })).toBeEnabled();
    expect(within(region).queryByRole('checkbox')).toBeNull();
  });

  it('shows nothing once the needed model is on this Mac', () => {
    const snapshot = poolSnapshot(
      {},
      { models: [...poolModels, { ...inkling, downloaded: true }] },
    );
    render(<Models backend={backendWith(snapshot, { network: paying() })} />);
    expect(screen.queryByText('Needed by the network')).toBeNull();
  });
});
