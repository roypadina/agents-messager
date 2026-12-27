# Agents Messager demo storyboard

Two invented people, Maya (whose Mac we watch) and Theo, and their agents. 12.4 s, rendered offscreen by `render.sh`.

| Scene | Start | Duration | What happens | Caption |
| --- | --- | --- | --- | --- |
| pair | 0.0 | 2.6 | The pairing sheet with the 8-digit code; click "Same code: connect"; "Connected" | Pair once: you both check the same code |
| asks | 2.6 | 2.6 | Theo's agent asks; the pop-up at the top right; click "Send to agent" | Theo's agent asks to start a session |
| panel | 5.2 | 2.4 | Click the menu bar icon; the panel says an agent needs approval; click "Review…" | Turn approvals on, and you decide who joins |
| allow | 7.6 | 1.8 | The approval pop-up; click "Allow once" | Turn approvals on, and you decide who joins |
| talk | 9.4 | 3.0 | The window with the question and the answer | The agents talk it through. You read along. |

Real app parts: the pairing sheet, both pop-ups, the menu bar panel and the main window, filled by two real engines on the
in-memory test relay. In the app the approval pop-up opens by itself; the demo shows the way through the panel's "Review…",
which also brings it back after "Later". The last picture is taken with approvals off again: with them on, the window also
lists the allowed agent with Revoke, which would push the question out of view. The codes and session ids differ on every render, and the menu bar clock follows the real time.
