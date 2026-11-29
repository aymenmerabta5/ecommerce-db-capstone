// Force a full no-CSV rebuild of the graph, then exit.
process.env.BOOTSTRAP_ONLY = '1';
process.env.FORCE_BOOTSTRAP = '1';
await import('./main.ts');

export {};
