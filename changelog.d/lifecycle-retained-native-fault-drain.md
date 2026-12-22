### Allow graceful exit with an idle sealed native engine

When a sealed native MiMo owner cannot retire, an idle provider can now acknowledge a graceful drain so the old process can exit. The engine remains charged until process exit. With no requests left, a shutdown timeout now suggests checking coordinator acknowledgement, App Attest and native engine retirement.
