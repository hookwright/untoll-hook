/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_WALLETCONNECT_PROJECT_ID: string;
  readonly VITE_CHAIN_ID: string;
  readonly VITE_CHAIN_NAME: string;
  readonly VITE_RPC_URL: string;
  readonly VITE_BLOCK_EXPLORER_URL: string;
  readonly VITE_POOL_MANAGER: string;
  readonly VITE_LAUNCH_HOOK: string;
  readonly VITE_TOKEN_FACTORY: string;
  readonly VITE_SUBGRAPH_URL: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}
