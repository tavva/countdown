# Hide Until Next Meeting — Design

## Purpose

Hide the circle now and have it come back by itself when the next meeting's
countdown would normally appear, without choosing a clock time.

## Behaviour

- The circle's right-click menu gains **Hide Countdown until next meeting**,
  above the 4am and "until…" items.
- The circle returns when a meeting it was not already counting down to is
  due to be shown. The usual event filters decide what counts.
- A meeting already being counted down to when the option is chosen is skipped:
  the circle stays hidden through it and returns for the following one. If the
  skipped meeting moves to a different time, it is no longer skipped.
- With no further meetings the circle stays hidden, however long that is.
- The choice survives a quit or restart.
- The menu bar pop-up says "Hidden until next meeting", with **Show now**.
- This and hiding until a time replace each other; the latest choice wins.

## Why there is no stored time

Countdown fetches only the next 60 minutes of events, so the next meeting's
time is usually unknown when the option is chosen. The model stores the state
instead and checks each update for a meeting to show. That also handles
meetings being added, moved or cancelled while hidden.

## Out of scope

- Fetching further ahead to show the return time.
- Hiding from the menu bar pop-up.
