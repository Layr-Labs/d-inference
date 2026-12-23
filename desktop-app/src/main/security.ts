import path from 'node:path';
import type { Action } from '../shared/contracts';
import { externalLinks } from '../shared/externalLinks';
import { socialLinks } from '../shared/socialLinks';

// Every trust decision the main process makes about renderer input, in one
// electron-free module so it can be audited and unit tested.

export const appOrigin = 'darkbloom://app/';

export const contentSecurityPolicy =
  "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; frame-src 'none'";

export interface IPCSender {
  sender: { mainFrame: unknown };
  senderFrame?: { url: string } | null;
}

// IPC is accepted only from the main frame of our own window, loaded from the
// packaged app origin (or the explicit development URL's origin).
export function isTrustedSender(event: IPCSender, window: unknown, devURL?: string) {
  const url = event.senderFrame?.url;
  return !(
    event.sender !== window ||
    event.senderFrame !== event.sender.mainFrame ||
    !url ||
    !(devURL
      ? new URL(url).origin === new URL(devURL).origin
      : new URL(url).protocol === 'darkbloom:' && new URL(url).hostname === 'app')
  );
}

export function allowedNavigation(url: string, devURL?: string) {
  return url.startsWith(devURL || appOrigin);
}

// Maps a darkbloom:// request to a file under the renderer root, or undefined
// for another host or any path that escapes the root.
export function rendererFile(root: string, requestURL: string) {
  const url = new URL(requestURL);
  const file = path.resolve(root, '.' + decodeURIComponent(url.pathname));
  if (url.host !== 'app' || !file.startsWith(root + path.sep)) return undefined;
  return file;
}

const links: Record<string, string> = externalLinks;
const linkHosts = ['console.darkbloom.dev', 'docs.darkbloom.dev', 'www.darkbloom.ai', 'github.com'];

// System Settings' Software Update pane, opened for Macs below the minimum macOS.
export const softwareUpdateURL =
  'x-apple.systempreferences:com.apple.Software-Update-Settings.extension';

// Resolves a renderer link target to an https URL on an allowlisted host.
// `link` is the device-link URL from the native backend's snapshot.
export function externalURL(target: unknown, deviceLinkURL: string | undefined) {
  const url =
    target === 'link'
      ? deviceLinkURL
      : typeof target === 'string' && Object.hasOwn(links, target)
        ? links[target]
        : undefined;
  if (
    !url ||
    new URL(url).protocol !== 'https:' ||
    !(
      (typeof target === 'string' && Object.hasOwn(socialLinks, target)) ||
      target === 'dbip' ||
      linkHosts.includes(new URL(url).hostname)
    )
  )
    throw new Error('Unsupported link');
  return url;
}

// A sandbox setup's browser approval page, from the installer's own event: https on a
// Darkbloom host only (darkbloom.dev, darkbloom.ai and their subdomains), without credentials.
export function approvalURL(value: unknown) {
  if (typeof value !== 'string' || value.length > 2048) throw new Error('Unsupported link');
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new Error('Unsupported link');
  }
  const host = url.hostname;
  const darkbloom = ['darkbloom.dev', 'darkbloom.ai'].some(
    (domain) => host === domain || host.endsWith('.' + domain),
  );
  if (url.protocol !== 'https:' || !darkbloom || url.username || url.password)
    throw new Error('Unsupported link');
  return url.toString();
}

export function clipboardText(text: unknown) {
  if (typeof text !== 'string' || text.length > 65536) throw new Error('Invalid clipboard value');
  return text;
}

// The runtime reads at most this many bytes of an action body (provider `DesktopHTTP`).
export const maxActionBytes = 16_384;

// Each action's own fields. A `?` field may be absent or null, which the runtime reads alike.
type Kind = 'text' | 'texts' | 'flag' | 'number' | 'schedule' | 'windows';
type Fields = Record<string, Kind | `${Kind}?`>;
const startFields: Fields = {
  models: 'texts',
  local: 'flag?',
  endpoint: 'flag?',
  network: 'flag?',
  solo: 'flag?',
};
const actionFields: Record<Action['action'], Fields> = {
  start: startFields,
  switch: startFields,
  stop: {},
  restart: {},
  update: {},
  diagnose: {},
  link: {},
  unlink: {},
  'account-signin': {},
  'account-signout': {},
  download: { model: 'text' },
  remove: { model: 'text' },
  cancel: { operation: 'text' },
  settings: {
    revision: 'text',
    name: 'text',
    idle_minutes: 'number',
    auto_update: 'flag',
    schedule: 'schedule?',
  },
  cooling: { enabled: 'flag', speed: 'number?', temperature: 'number?' },
  waitlist: { email: 'text', reasons: 'texts' },
  autopilot: { models: 'texts', pinned: 'texts', downloads: 'texts?', endpoint: 'flag?' },
  autopilot_pin: { models: 'texts' },
  autopilot_unpin: { models: 'texts' },
  autopilot_pause: {},
  autopilot_resume: {},
  autopilot_disable: {},
  autopilot_models: {},
  cluster_leave: {},
  sandbox_pause: {},
  sandbox_resume: {},
  sandbox_uninstall: {},
  sandbox_setup: {
    linux_slots: 'number?',
    macos_slots: 'number?',
    disks: 'texts?',
    wait_ready: 'flag?',
  },
  waitlist_join: { feature: 'text' },
  route: { route: 'text' },
  route_key: { key: 'text' },
  local_settings: { me_first: 'flag', me_first_idle_minutes: 'number' },
  tool_setup: { tool: 'text' },
  update_rollback: {},
};
const scheduleFields: Fields = { enabled: 'flag', windows: 'windows' };
const windowFields: Fields = { days: 'texts', start: 'text', end: 'text' };

// A renderer action, checked before the main process copies or serializes it: a known action
// with only its own fields, each of its type, rebuilt from those fields alone. Every string
// character and list item adds at least a byte to the body, so their running total is refused
// past the runtime's limit before more is read. The runtime still decides which values are valid.
export function rendererAction(value: unknown): Action {
  let left = maxActionBytes;
  const take = (size: number) => {
    left -= size;
    if (left < 0) throw new Error('Backend action too large');
  };
  const invalid = () => new Error('Invalid action');
  const text = (item: unknown) => {
    if (typeof item !== 'string') throw invalid();
    take(item.length);
    return item;
  };
  const list = <T>(item: unknown, readItem: (element: unknown) => T) => {
    if (!Array.isArray(item)) throw invalid();
    take(item.length);
    const copy: T[] = [];
    // Indexed, unlike `map`, so a hole is read as undefined and refused rather than kept.
    for (let index = 0; index < item.length; index++) copy.push(readItem(item[index]));
    return copy;
  };
  const read: Record<Kind, (item: unknown) => unknown> = {
    text,
    texts: (item) => list(item, text),
    flag: (item) => {
      if (typeof item !== 'boolean') throw invalid();
      return item;
    },
    number: (item) => {
      if (typeof item !== 'number' || !Number.isFinite(item)) throw invalid();
      return item;
    },
    schedule: (item) => object(item, scheduleFields),
    windows: (item) => list(item, (window) => object(window, windowFields)),
  };
  function object(item: unknown, fields: Fields) {
    if (!item || typeof item !== 'object' || Array.isArray(item)) throw invalid();
    const source = item as Record<string, unknown>;
    for (const key in source) if (!Object.hasOwn(fields, key)) throw invalid();
    const copy: Record<string, unknown> = {};
    for (const [key, kind] of Object.entries(fields)) {
      const field = source[key];
      const optional = kind.endsWith('?');
      if (field === undefined || field === null) {
        if (optional) continue;
        throw invalid();
      }
      copy[key] = read[(optional ? kind.slice(0, -1) : kind) as Kind](field);
    }
    return copy;
  }
  const name = (value as { action?: unknown } | null)?.action;
  if (typeof name !== 'string' || !Object.hasOwn(actionFields, name)) throw invalid();
  return object(value, { action: 'text', ...actionFields[name as Action['action']] }) as Action;
}
