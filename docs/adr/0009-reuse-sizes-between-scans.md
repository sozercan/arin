# 0009: Reuse sizes between scans only when nothing inside changed

**Status:** Accepted

## Context

Arin saves folder sizes and replays the FSEvents journal at the next scan to drop the ones that changed. An event names the folder whose direct contents changed. Arin treated it as a change to everything below that folder, so an event on the home folder or `~/Library`, which happen constantly, dropped every size. A repeated scan had no hits in about 21,000 lookups.

## Decision

- An event drops the sizes of the folder it names and of the folders that contain it. It drops everything below only when FSEvents asks for a rescan of the subtree.
- Replacing a folder raises an event on its parent only. Each saved size therefore records the item's device, inode and change time, read before measuring, and is used only while they still match.
- Events use real paths. Saved sizes are keyed by the resolved path, so a symlinked or differently cased project root still receives its events.
- Volumes without an event journal, such as network shares, are not cached. A different journal ID means the history can't be trusted, so every size is dropped.
- A reused cache saved about 5 seconds, and replaying a million event IDs took about 5 seconds. A gap of more than 750,000 IDs starts over without a replay. The replay runs alongside the process and open-file capture.
- Sizes of items that share blocks or hard links with anything outside are never saved, because their private size can change without an event inside them.

## Consequences

Two changes go unnoticed until something else inside the item changes, and both affect only the estimate: a file inside is cloned to somewhere outside it, or a parent folder is moved away, edited and moved back. The executor measures again without the cache, and the result is still the change in free space.
