// @vitest-environment jsdom
import { afterEach, beforeAll, expect, it } from 'vitest';
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import '@testing-library/jest-dom/vitest';
import { Settings } from '../src/renderer/features/Settings';
import { backendWith, operation, snapshot } from './onboardingFixtures';

let Home: typeof import('../src/renderer/features/Home').Home;
let previewBackend: typeof import('./previewBackend').previewBackend;
beforeAll(async () => {
  window.history.replaceState({}, '', '/?preview');
  ({ Home } = await import('../src/renderer/features/Home'));
  ({ previewBackend } = await import('./previewBackend'));
});
afterEach(cleanup);

it('asks before unlinking this Mac', () => {
  const backend = backendWith(snapshot({ linked: true }));
  render(<Settings backend={backend} />);
  fireEvent.click(screen.getByRole('button', { name: 'Unlink this Mac' }));
  const dialog = screen.getByRole('dialog', { name: 'Unlink this Mac?' });
  expect(backend.act).not.toHaveBeenCalled();
  fireEvent.click(within(dialog).getByRole('button', { name: 'Keep linked' }));
  expect(backend.act).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Unlink this Mac' }));
  fireEvent.click(
    within(screen.getByRole('dialog')).getByRole('button', { name: 'Unlink this Mac' }),
  );
  expect(backend.act).toHaveBeenCalledExactlyOnceWith({ action: 'unlink' });
});

it('does not request another link while one is pending', async () => {
  const base = await previewBackend();
  const unlinked = { ...base.state!, linked: false };
  const { rerender } = render(
    <Home backend={{ ...base, state: unlinked }} navigate={() => {}} openMachine={() => {}} />,
  );
  expect(screen.getByRole('button', { name: 'Link account' })).toBeEnabled();
  rerender(
    <Home
      backend={{
        ...base,
        state: { ...unlinked, operations: [operation('running', 'Linking…', 'link')] },
      }}
      navigate={() => {}}
      openMachine={() => {}}
    />,
  );
  expect(screen.getByRole('button', { name: 'Link account' })).toBeDisabled();
  const link = {
    url: 'https://console.darkbloom.dev/link',
    code: 'KXQF-7M2P',
    expires_at: 1,
    state: 'waiting',
  };
  rerender(
    <Home
      backend={{ ...base, state: { ...unlinked, link } }}
      navigate={() => {}}
      openMachine={() => {}}
    />,
  );
  expect(screen.queryByRole('button', { name: 'Link account' })).not.toBeInTheDocument();
  expect(screen.getByRole('button', { name: /KXQF-7M2P/ })).toBeVisible();
});

it('says a login for another coordinator is not sent here, and offers unlinking before linking', async () => {
  const backend = backendWith(snapshot({ linked: false, linked_elsewhere: true }));
  render(<Settings backend={backend} />);
  expect(screen.getByText('Linked to another coordinator')).toBeVisible();
  expect(
    screen.getByText(
      'This Mac’s login is for another coordinator, so it isn’t sent to this one. Unlink this Mac, then link it again.',
    ),
  ).toBeVisible();
  expect(screen.queryByRole('button', { name: 'Link account' })).not.toBeInTheDocument();
  fireEvent.click(screen.getByRole('button', { name: 'Unlink this Mac' }));
  fireEvent.click(
    within(screen.getByRole('dialog')).getByRole('button', { name: 'Unlink this Mac' }),
  );
  expect(backend.act).toHaveBeenCalledExactlyOnceWith({ action: 'unlink' });
  cleanup();

  const base = await previewBackend();
  render(
    <Home
      backend={{ ...base, state: { ...base.state!, linked: false, linked_elsewhere: true } }}
      navigate={() => {}}
      openMachine={() => {}}
    />,
  );
  expect(
    screen.getByText(
      'Linked to another coordinator: unlink this Mac in Settings, then link it again.',
    ),
  ).toBeVisible();
  expect(screen.queryByRole('button', { name: 'Link account' })).not.toBeInTheDocument();
});
