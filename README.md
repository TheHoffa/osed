# osed

Offline install of [mona v3](https://github.com/corelan/mona3) + pykd-ext into a Windows exploit-dev VM, with Python 2.7 and 3.9 side by side.

Everything downloads on the Linux host and reaches the VM over an RDP drive redirect — the VM never needs internet. Commit `offline/` and the Linux host doesn't either.

## Quick start

```bash
git clone https://github.com/TheHoffa/osed && cd osed
./install-mona.sh
xfreerdp3 /u:osed /p:PASSWORD /v:VM-IP /drive:mona-share,$HOME/mona-share +clipboard /dynamic-resolution
```

In the VM, **as Administrator**:

```
powershell -ExecutionPolicy Bypass -File \\tsclient\mona-share\install-mona.ps1
```

Two minutes. It verifies `import pykd` and `import keystone` in both interpreters before it finishes. Re-running is cheap — anything already correct is left alone.

## What you get

| | Version | Where |
|---|---|---|
| mona v3 | `main` | `C:\Tools\mona3` |
| Python 3.9 (32-bit) | ≥ 3.9.13 | `C:\Python39-32` |
| Python 2.7 (32-bit) | ≥ 2.7.18 | `C:\Python27` |
| pykd (wheel, per interpreter) | 0.3.4.15 | `<python>\Lib\site-packages` |
| keystone-engine (wheel) | 0.9.2 | `<python>\Lib\site-packages` |
| pykd-ext (`pykd.dll`) | 2.0.0.25 | `<Debuggers>\x86\winext`, `%LOCALAPPDATA%\DBG\EngineExtensions32` |
| `msdia140.dll` | from the pykd wheel | `Common Files\Microsoft Shared\VC`, registered |
| VC++ 2010 SP1 x86 | — | system |
| Workspace | yours | imported from `workspace/*.reg` |
| Launchers | — | `windbg-mona-py3.bat` / `-py2.bat`, desktop shortcuts |

## Using it

Pin the generated desktop shortcut — it already carries the run-as-administrator flag:

```
windbg.exe -c "!load pykd; as !mona !py -3.9 C:\Tools\mona3\mona.py"
```

`!mona` then works as normal, and `!py -2.7 C:\Tools\mona3\mona.py` gets you the other interpreter. Always pin the version — bare `!py` picks whichever one pykd-ext calls default, which is ambiguous with two installed.

Attach to something:

```powershell
C:\Tools\mona3\attach-process.ps1 -process-name syncbrs
C:\Tools\mona3\attach-process.ps1 -path 'C:\Tools\syncbreeze\syncbrs.exe' -process-name syncbrs
C:\Tools\mona3\attach-process.ps1 -service-name fastbackserver -process-name fastbackserver -commands 'bp fastbackserver!recvfrom'
```

Loads pykd and defines `!mona` before your commands. `-Py2` bootstraps on 2.7, `-NoMona` skips it, `-Workspace` / `-MonaPath` / `-WinDbg` override paths. Service targets get restarted on exit.

WinDBGX — *File > Settings > Debugging settings > Startup*:

```
!load pykd
as !mona !py -3.9 C:\Tools\mona3\mona.py
```

mona's output folder lives in `C:\Tools\mona3\mona.ini`, not on the command line:

```
workingfolder=C:\Tools\mona3\workingfolders\%p
```

`%p` is the process name, so each target gets its own folder. Check with `!mona config -get workingfolder`.

## Offline

Lookup order per file: already staged → `offline/` → download.

```bash
SAVE_OFFLINE=1 ./install-mona.sh   # populate offline/ from a connected box
OFFLINE=1      ./install-mona.sh   # never touch the network
LIST=1         ./install-mona.sh   # print filename|url, for an air-gapped host
```

Local copies are verified like downloads — size floor, HTML-error-page sniff, sha256 where known. Hardcoded PyPI hashes beat `offline/SHA256SUMS`, so a tampered local copy can't authorise itself.

~50 MB total, largest file 27 MB. Fits in plain git; use LFS if you bump versions often, since binaries don't delta-compress.

## Options

`install-mona.sh`:

| | Default | |
|---|---|---|
| `SHAREDIR` | `~/mona-share` | where the payload is staged |
| `SHARENAME` | `mona-share` | RDP drive name in the printed commands |
| `OFFLINEDIR` | `./offline` | local payload folder |
| `OFFLINE` | `auto` | `1` never download, `0` ignore `offline/` |
| `SAVE_OFFLINE` | `0` | vendor fetched files into `offline/` |
| `LIST` | `0` | print the manifest and exit |
| `WEW_SRC` | auto | explicit workspace path |
| `FORCE` | `0` | re-download everything |
| `RDP_USER` / `RDP_HOST` | — | only used in the printed `xfreerdp` line |

`install-mona.ps1` (env vars, set before running):

| | Default | |
|---|---|---|
| `MONA_SHARE` | `\\tsclient\mona-share` | payload location |
| `MONA_DIR` | `C:\Tools\mona3` | where `mona.py` lives |
| `MONA_PY2_FIRST` | unset | Python 2.7 ahead of 3.9 in `PATH` |
| `MONA_MIN_PY3` / `MONA_MIN_PY2` | `3.9.13` / `2.7.18` | version floors |
| `MONA_NO_UNINSTALL` | unset | keep an existing Python where it is |
| `MONA_EXPORT_WORKSPACE` | unset | `1` exports the registry workspace to the share |
| `MONA_WEW` | — | where to install a `.WEW` (ignored for a `.reg`) |

## Notes

**32-bit only.** WinDBG x86 + pykd-ext x86 + 32-bit Python. Runs fine on 64-bit Windows under WOW64; a 32-bit VM rejects amd64 installers outright (1633). Nothing amd64 is staged.

**Python 3.9 specifically**, because PyPI publishes a `cp39-win32` pykd wheel. A 3.10 or 3.11 on the box is ignored, never touched.

**Pythons are replaced, not upgraded.** Anything not already at the canonical path, right version, 32-bit, gets uninstalled and reinstalled there. One interpreter per line, same place on every VM, so `!py -3.9` can't resolve to a Python without pykd in it. `MONA_NO_UNINSTALL=1` opts out.

That also dodges a trap: the python.org bundle flips to `action: Modify` when a matching version is registered, silently ignores the `TargetDir` you passed, and inverts the feature flags — `PrependPath=0` *strips* `PATH`, `Shortcuts=0` *deletes* Start Menu entries — then exits `0`.

**Workspaces go in the registry, never a file.** `workspace/*.reg` is imported into `HKCU\Software\Microsoft\Windbg\Workspaces`, where WinDBG loads it at startup. A workspace value there is the same `WDWS` blob a `.wew` file is, so a `.WEW` converts byte-for-byte — no rebuilding the layout. Loading from a file instead (`-WF`) makes WinDBG show *"You should only open workspaces from trustworthy sources"* on **every** launch, with no way to suppress it: `-Q` is the *Save Workspace?* prompt, `-QS` is *Reload Source?*, nothing else touches it. `reg import` writes to the hive of the account running the installer, so debug as the account you install as.

**A workspace records the process it was attached to** and reattaches on load. One saved mid-session tears down a later attach — target `ModLoad` lines, then `Debuggee not connected`. Save with nothing attached.

**`!mona config -set` can't share a line with `as !mona`.** WinDBG parses a whole command line before running any of it, so the alias doesn't exist yet for commands after it and the call is read as a `mona` extension — silently doing nothing. Hence `mona.ini`.

## Troubleshooting

`!pykd.info` — pykd-ext version and every Python it can see.

- **Stale installer** — the script prints its version and path on the first two lines. `install-mona.sh` overwrites the share copy from its own directory every run, so editing only the share copy reverts silently. A stale copy also sits in `%USERPROFILE%\Desktop\install-mona\`.
- **Symbol / DIA complaints** — `regsvr32 "C:\Program Files (x86)\Common Files\Microsoft Shared\VC\msdia140.dll"`. Check `C:\Program Files\...` too; the Kits location varies.
- **`python` is the wrong version** — open a new terminal for the updated `PATH`. Inside WinDBG it's `!py -<version>` that decides, not `PATH`.
- **mona v2 stopped working** — expected, pykd-ext 2.0.0.25 is incompatible with pykd 0.2.0.x. Old files sit beside the new ones with a `.<timestamp>.bak` suffix.
- **64-bit assembly fails** — keystone missing for that interpreter; `windbglib.py` falls back to a small opcode cache.
- **`offline/<file> failed verification`** — truncated, an HTML error page, or an unpulled LFS stub. `git lfs pull`, or delete it and let it re-download.

## Credits

[corelan/mona3](https://github.com/corelan/mona3) and [corelan/CorelanTraining](https://github.com/corelan/CorelanTraining) — mona, pykd-ext builds, runtimes. Use Corelan's own `CorelanPyKDInstall.ps1` if your VM has internet.

Repackaged for offline / RDP-share deployment from [epi052/osed-scripts](https://github.com/epi052/osed-scripts).
