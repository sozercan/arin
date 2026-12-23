# 0008: Walk folder trees in one shared pool

**Status:** Accepted

## Context

A scan reads hundreds of thousands of folders. Walking each tree on one thread, with `find` for project discovery and `du` for the home overview, left a few large trees deciding how long the whole scan took. On an M1 Max with a warm file cache, reading a projects folder of 832,000 entries took 11.0 seconds on one thread, 2.8 seconds on eight and 2.6 seconds on sixteen.

## Decision

- Size walks, project discovery and repository discovery share one process-wide pool of at most eight workers. Searches are served before size walks, because time spent waiting counts against a search's deadline and a search that runs out of time misses projects. The limit applies to the scan, not to each tree, so concurrent rules don't multiply threads.
- Walks of the same kind take turns, one folder at a time. Serving the newest work first could leave the walk that started first waiting until its deadline passed.
- Workers finish in any order, so a tally keeps hard links and clone families unresolved until the walk ends and then applies the accounting in [0003](0003-estimate-and-measure-space.md). Per-folder totals merge the unresolved tallies of their subfolders, because a link family can be incomplete in each subfolder and complete in their parent.
- The home overview chooses folders by allocated blocks, as `du` reports them, except that a file hard-linked from several folders counts in each of them instead of only the first one read. It leaves out the subtrees it never reports. A folder that contains one is never reported itself, so the smaller total doesn't change the choice.
- A size walk that is cancelled or runs out of time reports no size instead of a partial one. Discovery returns what it found.
- A walk ends at its deadline or when it's cancelled, even while a worker is still inside a system call. Reads on a network share or disk that stopped responding can't be interrupted. The walk returns to its caller and gives up the places its workers held in the pool, so other walks continue. Until then, a stuck worker keeps its place.
- The searches that decide whether a folder holds a repository (`GitSafety`) still use `find`, whose exit status reports any folder it couldn't read.

## Consequences

Total folder reads stay about the same, so a scan uses more cores for less time. Subprocesses, mostly `git`, and trees that must be read again on every scan now limit the scan time.

A worker stuck on a disk that never responds stays blocked until the system call returns, so repeated scans of that disk can add blocked threads.
