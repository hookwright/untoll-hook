import type { ReactNode, ButtonHTMLAttributes } from "react";
import "./primitives.css";

/*
 * Shared UI primitives (the design-language building blocks).
 * Refactoring UI: build with a small set of reusable, consistently-styled pieces;
 * hierarchy comes from surface + weight + spacing, not from a border on everything.
 * Reuse before adding: every screen composes these, no per-screen bespoke chrome.
 */

export function Card({
  children,
  title,
  subtitle,
  glow,
}: {
  children: ReactNode;
  title?: ReactNode;
  subtitle?: ReactNode;
  glow?: boolean;
}) {
  return (
    <section className={`lh-card${glow ? " lh-card--glow" : ""}`}>
      {(title || subtitle) && (
        <header className="lh-card__head">
          {title && <h2 className="lh-card__title">{title}</h2>}
          {subtitle && <p className="lh-card__subtitle">{subtitle}</p>}
        </header>
      )}
      {children}
    </section>
  );
}

type ButtonProps = ButtonHTMLAttributes<HTMLButtonElement> & {
  variant?: "primary" | "secondary" | "buy" | "sell" | "ghost";
  full?: boolean;
};

export function Button({
  variant = "primary",
  full,
  className = "",
  children,
  ...rest
}: ButtonProps) {
  return (
    <button
      className={`lh-btn lh-btn--${variant}${full ? " lh-btn--full" : ""} ${className}`}
      {...rest}
    >
      {children}
    </button>
  );
}

export function Stat({
  label,
  value,
  hint,
  accent,
}: {
  label: string;
  value: ReactNode;
  hint?: string;
  accent?: boolean;
}) {
  return (
    <div className="lh-stat">
      <div className="lh-stat__label">{label}</div>
      <div className={`lh-stat__value tabular${accent ? " lh-stat__value--accent" : ""}`}>
        {value}
      </div>
      {hint && <div className="lh-stat__hint">{hint}</div>}
    </div>
  );
}

export function Field({
  label,
  hint,
  children,
  htmlFor,
}: {
  label: string;
  hint?: string;
  children: ReactNode;
  htmlFor?: string;
}) {
  return (
    <label className="lh-field" htmlFor={htmlFor}>
      <span className="lh-field__label">{label}</span>
      {children}
      {hint && <span className="lh-field__hint">{hint}</span>}
    </label>
  );
}

// A small inline notice: use for testnet / not-yet-wired states.
export function Notice({
  tone = "info",
  children,
}: {
  tone?: "info" | "warn" | "testnet";
  children: ReactNode;
}) {
  return <div className={`lh-notice lh-notice--${tone}`}>{children}</div>;
}
