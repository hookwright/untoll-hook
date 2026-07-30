import { BrowserRouter, Routes, Route, NavLink } from "react-router-dom";
import { ConnectButton } from "@rainbow-me/rainbowkit";
import { LaunchPage } from "./pages/LaunchPage";
import { ExplorePage } from "./pages/ExplorePage";
import { TradePage } from "./pages/TradePage";
import { RewardsPage } from "./pages/RewardsPage";
import "./App.css";

/*
 * App shell: header (brand + testnet banner + wallet connect), nav, routed pages.
 * The testnet banner is always visible (this is a testnet, and
 * the user must never mistake it for a live mainnet product). No "reviewed" or "mainnet"
 * claim anywhere. Working name only; no incumbent-affiliation copy.
 */

export function App() {
  return (
    <BrowserRouter>
      <div className="lh-app">
        <div className="lh-testnet-banner" role="status">
          Testnet. Do not send real value.
        </div>

        <header className="lh-header">
          <div className="container lh-header__inner">
            <NavLink to="/" className="lh-brand">
              <span className="lh-brand__mark" aria-hidden="true">
                ⟡
              </span>
              <span className="lh-brand__name">LaunchHook</span>
              <span className="lh-brand__tag">testnet</span>
            </NavLink>

            <nav className="lh-nav" aria-label="Primary">
              <NavLink to="/" end className="lh-nav__link">
                Explore
              </NavLink>
              <NavLink to="/launch" className="lh-nav__link">
                Launch
              </NavLink>
              <NavLink to="/rewards" className="lh-nav__link">
                Rewards
              </NavLink>
            </nav>

            <ConnectButton showBalance={false} chainStatus="icon" />
          </div>
        </header>

        <main className="container lh-main">
          <Routes>
            <Route path="/" element={<ExplorePage />} />
            <Route path="/launch" element={<LaunchPage />} />
            <Route path="/t/:poolId" element={<TradePage />} />
            <Route path="/rewards" element={<RewardsPage />} />
          </Routes>
        </main>

        <footer className="lh-footer container">
          <p>
            LaunchHook (working name). Non-custodial by design: you sign your own transactions and
            no admin can drain funds, liquidity, or the reward pool. Rewards are earned by active
            on-chain participation.
          </p>
        </footer>
      </div>
    </BrowserRouter>
  );
}
