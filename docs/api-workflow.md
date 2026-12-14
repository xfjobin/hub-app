# Hub AI development workflow (API / local machine use)

> Not a CLAUDE.md. Only for a future setup where Hub is built through the Claude API with Sonnet and Opus (e.g. from a home machine). Agents in other setups should not follow it unless told to.

## 1. Project context

Hub is my personal app, built almost entirely by AI coding agents. I don't write code. I decide what Hub does and how it looks; the agents decide how to build it.

Hub started as a web app and is becoming a native iPhone app on TestFlight, with an automatic monthly build.

Screens:

- **Today:** priority-first daily overview.
- **Week:** two-week day-by-day view.
- **Daily Brief:** podcast-style briefing with captions.
- **News:** deeper dives on what the Brief covered.
- **PC Remote:** remote control for my PC (in progress).
- **Reminders:** planned full reminders app with importance levels and chores.

Design is a top priority: Apple-inspired, dark mode first, careful typography, spacing, animation and interaction. Minimal but complete.

## 2. Where the rules live

This file is the source of truth for the API setup. Point both models at it at the start of every task. When a new convention is settled, add it here.

## 3. Model roles

### Sonnet: builder

Does almost all the work: features, UI, bug fixes, tests, refactors, and iterating with me. Follows existing architecture and conventions; prefers simple, maintainable code; doesn't change architecture or remove features without asking me.

### Opus: reviewer

Reviews Sonnet's work independently and critically, never rubber-stamps it. Focuses on security, regressions, edge cases, data handling, permissions, API integrations and architectural problems. Also takes over hard or recurring bugs.

Opus normally hands Sonnet clear findings to fix. It fixes things itself only for serious security issues or problems Sonnet has already failed to solve.

If only one model is doing the work, it does both roles itself.

## 4. Workflow

### Size the change first

- **Small:** fixes under about 50 lines, copy or styling tweaks, UI-only changes with no data, auth or network involved. Sonnet builds, tests, merges. No Opus review.
- **Substantial:** new features, anything touching data, storage, auth, permissions, API keys, networking or the build pipeline. Full process below.

### Full process

1. **Plan (Sonnet):** read the relevant code, list what will change and any conflicts. Ask me only if a requirement that affects functionality or UX is unclear.
2. **Build (Sonnet):** implement on a branch, never on main. Test it.
3. **Review (Opus):** review the diff plus the files it touches, not the whole codebase. Check it meets my request. Report findings as Critical, Important or Minor, each with a concrete fix.
4. **Fix (Sonnet):** fix Critical and Important findings, rerun tests. Minor ones can be fixed or logged.
5. **Merge:** only after Opus signs off and tests pass. Then report to me.

## 5. Security and quality

- No secrets or API keys in the repo, logs or debug output.
- Validate input; handle errors visibly.
- Check auth, permissions, local data storage and network requests.
- Watch dependencies for known vulnerabilities.
- Never call something secure just because it works or tests pass.
- Separate verified problems from possible ones and from suggestions.
- Never hide a failing test or call unverified work done.

## 6. Reporting to me

Keep it short. I'm the product owner, not the programmer.

- Anything that needs my decision, first.
- What changed, in plain words.
- Anything that could affect existing features.
- Security concerns.

Don't ask me technical questions the code or conventions can answer. Do ask before anything that changes how Hub works or looks, my data, privacy, or the app's direction.

## 7. Goal

A polished, reliable, secure daily app I can trust. Sonnet makes it fast, Opus makes it safe, and neither wastes effort re-reading what it doesn't need.
