import path from 'node:path';
import { socialLinks } from '../src/shared/socialLinks';
import { expect, it } from 'vitest';
import {
  allowedNavigation,
  clipboardText,
  externalURL,
  isTrustedSender,
  rendererAction,
  rendererFile,
} from '../src/main/security';
import type { Action } from '../src/shared/contracts';

const mainFrame = { url: 'darkbloom://app/index.html' };
const window = { mainFrame };

it('accepts IPC only from the main frame of our window on the app origin', () => {
  expect(isTrustedSender({ sender: window, senderFrame: mainFrame }, window)).toBe(true);
  // another webContents
  expect(isTrustedSender({ sender: { mainFrame }, senderFrame: mainFrame }, window)).toBe(false);
  // no window yet
  expect(isTrustedSender({ sender: window, senderFrame: mainFrame }, undefined)).toBe(false);
  // a subframe
  const child = { url: 'darkbloom://app/index.html' };
  expect(isTrustedSender({ sender: window, senderFrame: child }, window)).toBe(false);
  // destroyed frame
  expect(isTrustedSender({ sender: window, senderFrame: null }, window)).toBe(false);
  // wrong origin in the main frame
  const remote = { url: 'https://evil.example/' };
  expect(
    isTrustedSender({ sender: { mainFrame: remote }, senderFrame: remote }, { mainFrame: remote }),
  ).toBe(false);
});

it('uses the development origin only when a development URL is set', () => {
  const dev = { url: 'http://127.0.0.1:4318/?preview' };
  const devWindow = { mainFrame: dev };
  expect(isTrustedSender({ sender: devWindow, senderFrame: dev }, devWindow)).toBe(false);
  expect(
    isTrustedSender({ sender: devWindow, senderFrame: dev }, devWindow, 'http://127.0.0.1:4318/'),
  ).toBe(true);
  expect(
    isTrustedSender({ sender: window, senderFrame: mainFrame }, window, 'http://127.0.0.1:4318/'),
  ).toBe(false);
  expect(allowedNavigation('darkbloom://app/index.html')).toBe(true);
  expect(allowedNavigation('https://evil.example/')).toBe(false);
  expect(allowedNavigation('http://127.0.0.1:4318/x', 'http://127.0.0.1:4318/')).toBe(true);
});

it('serves only files under the renderer root on the app host', () => {
  const root = path.resolve('/opt/darkbloom/renderer');
  expect(rendererFile(root, 'darkbloom://app/index.html')).toBe(path.join(root, 'index.html'));
  expect(rendererFile(root, 'darkbloom://app/assets/a.js')).toBe(path.join(root, 'assets/a.js'));
  expect(rendererFile(root, 'darkbloom://other/index.html')).toBeUndefined();
  expect(rendererFile(root, 'darkbloom://app/..%2fmain.cjs')).toBeUndefined();
  // The URL parser collapses encoded dot segments at the root, so this stays inside.
  expect(rendererFile(root, 'darkbloom://app/%2e%2e/%2e%2e/etc/passwd')).toBe(
    path.join(root, 'etc/passwd'),
  );
  expect(rendererFile(root, 'darkbloom://app/')).toBeUndefined();
});

it('opens only allowlisted https links', () => {
  expect(externalURL('docs', undefined)).toBe('https://docs.darkbloom.dev');
  expect(externalURL('link', 'https://console.darkbloom.dev/link?code=1')).toBe(
    'https://console.darkbloom.dev/link?code=1',
  );
  expect(() => externalURL('link', undefined)).toThrow('Unsupported link');
  expect(() => externalURL('link', 'http://console.darkbloom.dev/')).toThrow('Unsupported link');
  expect(() => externalURL('link', 'https://evil.example/')).toThrow('Unsupported link');
  expect(() => externalURL('toString', undefined)).toThrow('Unsupported link');
  expect(() => externalURL('__proto__', undefined)).toThrow('Unsupported link');
});

it('bounds clipboard writes', () => {
  expect(clipboardText('key')).toBe('key');
  expect(() => clipboardText(42)).toThrow('Invalid clipboard value');
  expect(() => clipboardText('x'.repeat(65537))).toThrow('Invalid clipboard value');
});

it('opens fixed social destinations without expanding device-link hosts', () => {
  expect(externalURL('github', undefined)).toBe(socialLinks.github);
  expect(externalURL('slack', undefined)).toBe(socialLinks.slack);
  expect(externalURL('x', undefined)).toBe(socialLinks.x);
  expect(() => externalURL('link', socialLinks.x)).toThrow('Unsupported link');
  expect(() => externalURL('link', socialLinks.slack)).toThrow('Unsupported link');
  expect(externalURL('dbip', undefined)).toBe('https://db-ip.com');
  expect(() => externalURL('link', 'https://db-ip.com')).toThrow('Unsupported link');
});

// Each action as the renderer sends it, as `rendererAction` must pass it on.
const sentActions: Action[] = [
  { action: 'start', models: [], local: false },
  { action: 'start', models: ['gemma-4-26b'], local: false, endpoint: true },
  { action: 'switch', models: ['gemma-4-26b', 'qwen-3.5-9b'] },
  { action: 'stop' },
  { action: 'account-signin' },
  { action: 'download', model: 'gemma-4-26b' },
  { action: 'remove', model: 'mlx-community/Qwen3.5-9B-4bit' },
  { action: 'cancel', operation: '0b7f4c1e-6d2a-4f53-9a3e-2c8d5b1f7e90' },
  {
    action: 'settings',
    revision: 'r-41',
    name: 'Studio Mac',
    idle_minutes: 30,
    auto_update: true,
    schedule: { enabled: true, windows: [{ days: ['mon', 'tue'], start: '09:00', end: '17:30' }] },
  },
  { action: 'cooling', enabled: true, speed: 70, temperature: 55 },
  { action: 'cooling', enabled: false },
  { action: 'waitlist', email: 'owner@example.com', reasons: ['memory', 'macos'] },
  {
    action: 'autopilot',
    models: ['gemma-4-26b'],
    pinned: ['gemma-4-26b'],
    downloads: ['qwen-3.5-9b'],
    endpoint: false,
  },
  { action: 'autopilot_pin', models: ['gemma-4-26b'] },
  { action: 'autopilot_models' },
  { action: 'start', models: ['gemma-4-26b'], solo: true },
  { action: 'switch', models: ['gemma-4-26b'], network: true },
  { action: 'cluster_leave' },
  { action: 'sandbox_pause' },
  { action: 'sandbox_resume' },
  { action: 'sandbox_uninstall' },
  { action: 'sandbox_setup' },
  {
    action: 'sandbox_setup',
    linux_slots: 2,
    macos_slots: 1,
    disks: ['/Volumes/SSD'],
    wait_ready: true,
  },
  { action: 'waitlist_join', feature: 'sandbox' },
  { action: 'route', route: 'my-macs-first' },
  { action: 'route_key', key: 'example' },
  { action: 'local_settings', me_first: true, me_first_idle_minutes: 5 },
  { action: 'tool_setup', tool: 'opencode' },
  { action: 'update_rollback' },
];

it('passes on every action the renderer sends, serialized exactly as before', () => {
  for (const action of sentActions) {
    const checked = rendererAction(action);
    expect(checked).not.toBe(action);
    expect(JSON.stringify(checked)).toBe(JSON.stringify(action));
  }
});

it('drops an optional field that is undefined or null, as the runtime reports a schedule', () => {
  const settings = {
    action: 'settings',
    revision: 'r-41',
    name: 'Studio Mac',
    idle_minutes: 30,
    auto_update: false,
  } as const;
  expect(rendererAction({ ...settings, schedule: null })).toEqual(settings);
  expect(rendererAction({ ...settings, schedule: undefined })).toEqual(settings);
  expect(rendererAction({ action: 'start', models: ['a'], local: undefined })).toEqual({
    action: 'start',
    models: ['a'],
  });
});

it('refuses an action that is not one the app sends, or has a field of the wrong shape', () => {
  const settings = {
    action: 'settings',
    revision: 'r-41',
    name: 'Studio Mac',
    idle_minutes: 30,
    auto_update: true,
  };
  const window = { days: ['mon'], start: '09:00', end: '17:00' };
  for (const value of [
    null,
    'stop',
    ['stop'],
    {},
    { action: 'shutdown' },
    { action: 'constructor' },
    { action: 'toString' },
    { action: 7 },
    // Fields of another action, or none the app sends.
    { action: 'stop', id: '0b7f4c1e-6d2a-4f53-9a3e-2c8d5b1f7e90' },
    { action: 'stop', model: 'gemma-4-26b' },
    // Missing or mistyped fields.
    { action: 'download' },
    { action: 'download', model: null },
    { action: 'start', models: 'gemma-4-26b' },
    { action: 'start', models: [7] },
    { action: 'start', models: [, 'gemma-4-26b'] },
    { action: 'start', models: [], local: 'yes' },
    { action: 'start', models: [], solo: 1 },
    { action: 'switch', models: [], network: 'yes' },
    { action: 'sandbox_setup', disks: [1] },
    { action: 'sandbox_setup', linux_slots: Infinity },
    { action: 'cluster_leave', models: [] },
    { action: 'route_key' },
    { action: 'route', route: 'this-mac', key: 'example' },
    { action: 'local_settings', me_first: true },
    { action: 'waitlist_join', feature: false },
    { action: 'cooling', enabled: 1 },
    { action: 'cooling', enabled: true, speed: Number.NaN },
    { ...settings, idle_minutes: '30' },
    { ...settings, idle_minutes: Number.POSITIVE_INFINITY },
    { ...settings, auto_update: undefined },
    { ...settings, schedule: [] },
    { ...settings, schedule: { enabled: true, windows: [window], timezone: 'UTC' } },
    { ...settings, schedule: { enabled: true, windows: [{ ...window, days: 'mon' }] } },
    { ...settings, schedule: { enabled: true, windows: [{ ...window, extra: true }] } },
  ])
    expect(() => rendererAction(value), JSON.stringify(value)).toThrow('Invalid action');
});

it('refuses an action past the runtime body limit before reading the rest of it', () => {
  // The model name and the action's own name share the 16,384 bytes the runtime reads.
  expect(rendererAction({ action: 'download', model: 'm'.repeat(16_376) })).toBeTruthy();
  expect(() => rendererAction({ action: 'download', model: 'm'.repeat(16_377) })).toThrow(
    'Backend action too large',
  );
  // A long list is refused by its length, before any of its items is read.
  let itemsRead = 0;
  const models = new Proxy(Array<string>(1_000_000), {
    get(target, key, receiver) {
      if (typeof key === 'string' && /^\d+$/.test(key)) itemsRead++;
      return Reflect.get(target, key, receiver);
    },
  });
  expect(() => rendererAction({ action: 'switch', models })).toThrow('Backend action too large');
  expect(itemsRead).toBe(0);
  // Small items count too: here the windows add up past the limit together.
  const day = { days: Array(1_200).fill('mon'), start: '09:00', end: '17:00' };
  const schedule = { enabled: false, windows: Array(14).fill(day) };
  expect(() =>
    rendererAction({
      action: 'settings',
      revision: 'r-41',
      name: 'Studio Mac',
      idle_minutes: 30,
      auto_update: true,
      schedule,
    }),
  ).toThrow('Backend action too large');
});
