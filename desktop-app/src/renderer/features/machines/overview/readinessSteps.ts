import type { DesktopStatus, NativeModel, Operation, Snapshot } from '../../../../shared/contracts';
import { operationLabel } from '../../../components/operations/labels';
import { modelName } from '../../../models/facts';
import type { ReadinessStep, StepAction } from './readiness';

const chooseModels: StepAction = { kind: 'route', route: 'models', label: 'Choose models' };
const restart: StepAction = {
  kind: 'act',
  action: { action: 'restart' },
  label: 'Restart serving',
};

function modelList(names: string[]) {
  return names.length > 1 ? `${names.slice(0, -1).join(', ')} and ${names.at(-1)}` : names[0] || '';
}
const displayNames = (models: NativeModel[]) =>
  modelList(models.map((model) => model.display_name));
const isAre = (count: number) => (count === 1 ? 'is' : 'are');

export function runtimeStep(status: DesktopStatus): ReadinessStep {
  if (status.state === 'connecting' || status.state === 'installing')
    return {
      id: 'runtime',
      title:
        status.state === 'installing'
          ? 'Installing the Darkbloom CLI'
          : 'Reconnecting to the Darkbloom CLI',
      detail:
        status.state === 'installing'
          ? 'This can take a few minutes.'
          : 'The app reconnects automatically.',
      actions: [],
    };
  const missing = status.state === 'missing';
  return {
    id: 'runtime',
    title: missing ? 'Install the Darkbloom CLI' : 'Repair the Darkbloom CLI',
    detail: status.message || 'The app can’t reach the Darkbloom CLI on this Mac.',
    actions: [{ kind: 'install', label: missing ? 'Install CLI' : 'Repair CLI' }],
  };
}

export const operationStep = (operation: Operation): ReadinessStep => ({
  id: 'operation',
  title: operationLabel(operation),
  detail: 'Wait for it to finish.',
  actions: [],
});

// Shown on This Mac and Home while an existing provider runs a macOS release below the minimum
// for new providers.
export const updateMacOSDetail = 'Darkbloom needs macOS 27 or later. Update macOS to keep serving.';

export const macosStep = (): ReadinessStep => ({
  id: 'macos',
  title: 'Update macOS',
  detail: updateMacOSDetail,
  actions: [{ kind: 'software-update', label: 'Open Software Update' }],
});

export function updateStep(available: boolean): ReadinessStep {
  return {
    id: 'update',
    title: 'Update Darkbloom',
    detail: available
      ? 'This version can no longer receive network requests.'
      : 'This version can no longer receive network requests, and a compatible update isn’t available yet.',
    actions: available ? [{ kind: 'act', action: { action: 'update' }, label: 'Update now' }] : [],
  };
}

function startStep(startable: NativeModel[]): ReadinessStep {
  return startable.length
    ? {
        id: 'start',
        title: 'Start serving',
        detail: `${displayNames(startable)} ${isAre(startable.length)} selected and ready to serve.`,
        actions: [
          {
            kind: 'act',
            action: { action: 'start', models: startable.map((model) => model.id) },
            label: 'Start serving',
          },
          chooseModels,
        ],
      }
    : {
        id: 'choose',
        title: 'Choose models to serve',
        detail: 'Select at least one downloaded model, then start serving.',
        actions: [chooseModels],
      };
}

export function linkStep(state: Snapshot): ReadinessStep {
  return state.link
    ? {
        id: 'link',
        title: 'Finish linking this Mac',
        detail:
          'Enter this code on the link page to attribute this Mac’s earnings to your account.',
        code: state.link.code,
        actions: [{ kind: 'link-page', label: 'Open link page' }],
      }
    : {
        id: 'link',
        title: 'Link this Mac',
        detail: 'Linking attributes this Mac’s earnings to your account.',
        actions: [{ kind: 'act', action: { action: 'link' }, label: 'Link account' }],
      };
}

// The single most relevant provider fact that keeps This Mac from serving.
export function providerStep(state: Snapshot): [ReadinessStep, 'block' | 'wait'] | undefined {
  const downloaded = state.models.filter((model) => model.downloaded);
  const chosen = state.models.filter((model) => model.serving);
  const crashed = (state.activity.models || [])
    .filter((slot) => slot.state === 'crashed')
    .map((slot) => modelName(state.models, slot.model));
  if (state.state === 'draining')
    return [
      {
        id: 'draining',
        title: 'Finishing current requests',
        detail:
          'This Mac takes no new requests and earns nothing new while it finishes the current ones.',
        actions: [],
      },
      'wait',
    ];
  if (state.state === 'starting')
    return [
      {
        id: 'starting',
        title: 'Starting to serve',
        detail: 'Requests are served once this Mac connects.',
        actions: [],
      },
      'wait',
    ];
  if (state.state === 'stale')
    return [
      {
        id: 'stale',
        title: 'Restart serving',
        detail:
          'This Mac is still serving, but its status is out of date. Restart serving if this lasts.',
        actions: [restart],
      },
      'block',
    ];
  if (state.provider_status === 'untrusted')
    return [
      {
        id: 'verification',
        title: 'Verification needed',
        detail: 'This Mac is not authorized to receive network requests yet.',
        actions: [],
      },
      'block',
    ];
  if (state.provider_status === 'offline')
    return [
      {
        id: 'connection',
        title: 'Connecting to the network',
        detail: 'Waiting for the network connection.',
        actions: [],
      },
      'wait',
    ];
  if (!downloaded.length)
    return [
      {
        id: 'download',
        title: 'Download a model',
        detail: 'This Mac has no models on disk yet.',
        actions: [{ kind: 'route', route: 'models', label: 'Browse models' }],
      },
      'block',
    ];
  if (state.state === 'stopped')
    return [
      startStep(
        chosen.filter((model) => model.downloaded && model.eligible && model.network !== false),
      ),
      'block',
    ];
  if (!chosen.length)
    return [
      {
        id: 'choose',
        title: 'Choose models to serve',
        detail: 'Select at least one downloaded model.',
        actions: [chooseModels],
      },
      'block',
    ];
  if (crashed.length)
    return [
      {
        id: 'crashed',
        title: 'Restart serving',
        detail: `${modelList(crashed)} stopped unexpectedly.`,
        actions: [restart],
      },
      'block',
    ];
  if (!chosen.some((model) => model.loaded))
    return [
      {
        id: 'loading',
        title: 'Loading models',
        detail: `${displayNames(chosen)} ${isAre(chosen.length)} loading into memory. Requests are served once loading finishes.`,
        actions: [],
      },
      'wait',
    ];
}
