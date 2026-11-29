// One-shot bootstrap: build the graph from Postgres and exit.
// Safe to run when the graph is already bootstrapped (it does nothing);
// set FORCE_BOOTSTRAP=1 (or use `bun run rebuild`) to rebuild.
process.env.BOOTSTRAP_ONLY = '1';
await import('./main.ts');

export {};
