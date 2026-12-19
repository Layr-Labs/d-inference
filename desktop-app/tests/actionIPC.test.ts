import { beforeEach, expect, it, vi } from 'vitest';
import type { Backend } from '../src/main/backend';
import type { MainWindow } from '../src/main/window';

const handlers = new Map<string, (event: unknown, ...args: unknown[]) => unknown>();
vi.mock('electron', () => ({
  app: { isPackaged: false, getAppPath: () => '/app' },
  clipboard: { writeText: () => {} },
  shell: { openExternal: async () => {} },
  ipcMain: { handle: (channel: string, callback: never) => handlers.set(channel, callback) },
}));

const mainFrame = { url: 'darkbloom://app/index.html' };
const webContents = { mainFrame, on: () => {} };
const trusted = { sender: webContents, senderFrame: mainFrame };
const act = vi.fn(async (action: { action: string }) => ({ id: 'x', action: action.action }));
const sendAction = (action: unknown) => handlers.get('backend:act')!(trusted, action);

beforeEach(async () => {
  handlers.clear();
  act.mockClear();
  const { registerIPC } = await import('../src/main/ipc');
  registerIPC({
    window: { webContents, send: () => {} } as unknown as MainWindow,
    backend: { act } as unknown as Backend,
    updates: {} as never,
    smokeTest: false,
    devURL: undefined,
  });
});

it('hands the backend a checked copy of the renderer’s action', async () => {
  const action = {
    action: 'settings',
    revision: 'r-41',
    name: 'Studio Mac',
    idle_minutes: 30,
    auto_update: true,
    schedule: null,
  };
  await sendAction(action);
  expect(act).toHaveBeenCalledExactlyOnceWith({
    action: 'settings',
    revision: 'r-41',
    name: 'Studio Mac',
    idle_minutes: 30,
    auto_update: true,
  });
  expect(act.mock.calls[0][0]).not.toBe(action);
});

it('refuses a malformed or oversized action before the backend serializes it', () => {
  expect(() => sendAction({ action: 'stop', id: '0b7f4c1e-6d2a-4f53-9a3e-2c8d5b1f7e90' })).toThrow(
    'Invalid action',
  );
  expect(() => sendAction({ action: 'download', model: ['gemma-4-26b'] })).toThrow(
    'Invalid action',
  );
  expect(() => sendAction({ action: 'download', model: 'm'.repeat(20_000) })).toThrow(
    'Backend action too large',
  );
  expect(act).not.toHaveBeenCalled();
});
