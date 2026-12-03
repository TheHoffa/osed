# osed-mona3-setup

Offline deployment of [mona v3](https://github.com/corelan/mona3) + pykd-ext into a
Windows exploit-dev VM, with **Python 2.7.18 and Python 3.9.13 side by side**.

Everything is downloaded on the Linux host and handed to the VM over an RDP drive redirect, so the VM itself never needs internet access. Stage the payload into `offline/` once and the Linux host doesn't need it either.

## Why both Pythons

mona v2 shipped `pykd.pyd` — a binary with the interpreter compiled in, so only Python 2.7 ever worked. 
mona v3 uses **pykd-ext**, a bootstrapper extension that loads whichever interpreter you ask for at runtime, and `mona.py` itself is 2/3-compatible.
One install, two interpreters:

```
!load pykd
!py -3.9 C:\Tools\mona3\mona.py
!py -2.7 C:\Tools\mona3\mona.py
```

## Layout

```
.
├── install-mona.sh          # run on Kali: stage the payload into a share folder
├── install-mona.ps1         # run in the VM (elevated): install everything
├── offline/                 # optional: the payload itself, committed to the repo
│   ├── SHA256SUMS
│   ├── python-3.9.13.exe
│   └── ...
└── workspace/
    └── osed-workspace.WEW   # optional: your own WinDBG workspace
```

Drop your `.WEW` in `workspace/` and it gets installed automatically. 
Omit it and that step is skipped.

`install-mona.ps1` is source, not payload — it never goes in `offline/`, and is always taken from the clone.

## Quick start

On Kali:

```bash
git clone https://github.com/<you>/osed-mona3-setup
cd osed-mona3-setup
./install-mona.sh
```

Then connect with the share redirected:

```bash
xfreerdp3 /u:Offsec /p:password /v:<vm-ip> /drive:mona-share,$HOME/mona-share +clipboard /dynamic-resolution
```

In the VM, from an **Administrator** terminal (works in both cmd.exe and PowerShell):

```
powershell -ExecutionPolicy Bypass -File \\tsclient\mona-share\install-mona.ps1
```

Takes a couple of minutes. The first line it prints is its own version and the path it was loaded from — check that if behaviour looks stale. It finishes by verifying `import pykd` and `import keystone` in every interpreter it found.

## Running without internet

Every payload file can live in `offline/` next to `install-mona.sh`, so a clone carries its own copy. Lookup order per file: already staged in `$SHAREDIR` → `offline/` → download.

Populate it once from a connected box:

```bash
SAVE_OFFLINE=1 ./install-mona.sh
git add offline && git commit -m 'offline payload'
```

After that, on any clone:

```bash
OFFLINE=1 ./install-mona.sh     # never touches the network
```

Files in `offline/` are verified exactly like downloads: size floor, HTML-error-page sniff, and sha256 where a hash is known. `SAVE_OFFLINE=1` also writes `offline/SHA256SUMS`, covering the files PyPI doesn't publish hashes for (the python.org installers, the Corelan zips). The hardcoded PyPI hashes in the script always take precedence over that manifest, so a tampered local copy can't authorise itself by shipping a matching line.

For a genuinely air-gapped host, print the manifest and feed it to whatever has internet:

```bash
LIST=1 ./install-mona.sh      # prints "filename|url" per line
```

The payload is roughly 50 MB; the largest single file is about 27 MB, so it fits in plain git without LFS. If you expect to bump versions often, consider LFS — binaries don't delta-compress, so each bump adds the full payload to history permanently:

```bash
git lfs install
printf 'offline/** filter=lfs diff=lfs merge=lfs -text\n' >> .gitattributes
```

## Scope

32-bit only, deliberately: WinDBG x86 + pykd-ext x86 + 32-bit Python is the one
supported combination. That runs fine on 64-bit Windows under WOW64, and a
32-bit VM rejects amd64 installers outright (exit 1633,
`ERROR_INSTALL_PLATFORM_UNSUPPORTED`). Nothing amd64 is staged or installed.

## What gets installed

| Component | Version | Location |
|---|---|---|
| mona v3 (`mona.py`, `windbglib.py`) | `main` | `C:\Tools\mona3` (+ copies in the Debuggers folders) |
| Python 3.9 (32-bit) | ≥ 3.9.13 | `C:\Python39-32` (any other 3.9 is removed first) |
| Python 2.7 (32-bit) | ≥ 2.7.18 | `C:\Python27` (any other 2.7 is removed first) |
| pykd (pip wheel, per interpreter) | 0.3.4.15 | `<python>\Lib\site-packages\pykd` |
| keystone-engine (pip wheel) | 0.9.2 | `<python>\Lib\site-packages\keystone` |
| pykd-ext bootstrapper (`pykd.dll`) | 2.0.0.25 | `<Debuggers>\<arch>\winext` + `%LOCALAPPDATA%\DBG\EngineExtensions32` |
| `msdia140.dll` | from the pykd wheel | `Common Files\Microsoft Shared\VC`, registered |
| VC++ 2010 SP1 runtime (x86) | — | system |
| Workspace (`.WEW`) | yours | `C:\<name>.WEW` (override with `MONA_WEW`) |
| Launchers | — | `windbg-mona-py3.bat` / `-py2.bat` + desktop shortcuts |

Python 3.9 is used because PyPI publishes a matching `cp39-win32` pykd wheel, so the whole thing stays offline-installable, and because Corelan recommends 3.9 for mona v3 under WinDBG. Since the wheel is `cp39`, only 3.9.x will do — a 3.10 or 3.11 on the box is ignored, not upgraded from.

## How Python is found (and replaced)

The installer looks in `HKLM\SOFTWARE\WOW6432Node\Python\PythonCore\<ver>\InstallPath` (and the native and HKCU views), then runs each candidate to confirm its real version and bitness — a path or a registry key is never trusted on its own.

An interpreter is left alone only if it is **already at the canonical path**, in the right line, 32-bit, and at or above the version floor. Anything else — an older 3.9, or a perfectly good 3.9 living in `C:\Program Files\Python39` — is **uninstalled and reinstalled** at `C:\Python39-32` (or `C:\Python27`).

That is deliberate. The point is one registered interpreter per line, in a known place, on every VM: `!py -3.9` then cannot resolve to some other Python that has no pykd in it. Set `MONA_NO_UNINSTALL=1` to keep an existing install and use it where it lives.

The version floor is `3.9.13` / `2.7.18`, overridable with `MONA_MIN_PY3` / `MONA_MIN_PY2`. Since the wheel is `cp39`, only 3.9.x will do — a 3.10 or 3.11 on the box is ignored, never touched.

Uninstalling first also sidesteps a trap. The python.org bundle reads its own registry key, sets `TargetDir` from it and flips to `action: Modify` when a matching version is already installed, at which point the `TargetDir` you passed is silently ignored — Windows Installer will not relocate an installed product. In Modify mode the flags for a *fresh* install become destructive:

| Flag | Fresh install | Modify |
|---|---|---|
| `PrependPath=0` | don't add to `PATH` | uninstall `path_AllUsers` — **strips** Python from `PATH` |
| `Shortcuts=0` | don't create them | `REMOVE="Shortcuts"` — **deletes** the Start Menu entries |
| `Include_test=0` | skip the test suite | uninstall `test_AllUsers` |

and the bundle still exits `0x0`. Because nothing of that line is registered by the time the installer runs, it is always a fresh install and the flags mean what they say.

If an uninstall is refused or fails, whatever survived is used in place rather than leaving two competing interpreters registered. Dead `PATH` entries left behind by a removed install are pruned.

## Options

`install-mona.sh` (environment variables):

| Variable | Default | Meaning |
|---|---|---|
| `SHAREDIR` | `~/mona-share` | where the payload is staged |
| `SHARENAME` | `mona-share` | RDP drive name used in the printed commands |
| `OFFLINEDIR` | `./offline` | local payload folder |
| `OFFLINE` | `auto` | `1` = never download, `0` = ignore `offline/`, `auto` = local first |
| `SAVE_OFFLINE` | `0` | copy every fetched file into `offline/` and write `SHA256SUMS` |
| `LIST` | `0` | print `filename\|url` for the whole payload and exit |
| `WEW_SRC` | auto | explicit path to a `.WEW` |
| `FORCE` | `0` | re-download everything |
| `RDP_USER` / `RDP_HOST` | `Offsec` / placeholder | only used in the printed `xfreerdp` line |

`install-mona.ps1` (environment variables, set before running):

| Variable | Default | Meaning |
|---|---|---|
| `MONA_SHARE` | `\\tsclient\mona-share` | payload location |
| `MONA_DIR` | `C:\Tools\mona3` | where `mona.py` lives |
| `MONA_WEW` | `C:\<staged name>` | where to install the workspace |
| `MONA_PY2_FIRST` | unset | put Python 2.7 ahead of 3.9 in `PATH` |
| `MONA_MIN_PY3` | `3.9.13` | minimum acceptable 3.9.x |
| `MONA_MIN_PY2` | `2.7.18` | minimum acceptable 2.7.x |
| `MONA_NO_UNINSTALL` | unset | keep an existing Python where it is instead of replacing it |

Re-running is safe and cheap: an interpreter already at the canonical path, in the right line and version, is left untouched, and anything it replaces (old `pykd.pyd`/`pykd.dll`, old `mona.py`, an existing `.WEW`) is backed up with a timestamp suffix first. Installer logs land in `%USERPROFILE%\Desktop\install-mona\python-<ver>.install.log`.

## Using it

The generated desktop shortcut runs:

```
windbg.exe -WF C:\osed-workspace.WEW -c "!load pykd; as !mona !py -3.9 C:\Tools\mona3\mona.py"
```

Right-click it and **Pin to taskbar**. It already carries the "run as administrator" flag, which WinDBG needs to attach to processes.

The working folder is *not* on that command line — `!mona config -set ...` can't run on the same line that defines the `!mona` alias, because WinDBG parses the whole line before the alias exists. It's seeded into `C:\Tools\mona3\mona.ini` instead:

```
workingfolder=C:\Tools\mona3\workingfolders\%p
```

`%p` expands to the debuggee's process name, so each target gets its own mona output folder. Check it with `!mona config -get workingfolder`.

The batch launchers (`windbg-mona-py3.bat`, next to `windbg.exe`) do the same thing and additionally put the interpreter on `PATH` for the session. They deliberately don't set `PYTHONHOME` — pykd-ext resolves each interpreter through its own registry key, and a hardcoded `PYTHONHOME` would point the *other* interpreter at the wrong stdlib.

For WinDBGX, put this in *File > Settings > Debugging settings > Startup*:

```
!load pykd
as !mona !py -3.9 C:\Tools\mona3\mona.py
```

Note the explicit `-3.9`. Bare `!py` uses whichever interpreter pykd-ext has marked as default, which is ambiguous once two are installed.

## Troubleshooting

```
!pykd.info      # pykd-ext version + every Python it can see
```

- **The VM is running an old copy of the installer** — the script prints its version and `$PSCommandPath` on the first two lines. Note that `install-mona.sh` copies `install-mona.ps1` from its own directory over the share on every run, so editing only the share copy and then restaging silently reverts it. There's also a stale copy in `%USERPROFILE%\Desktop\install-mona\` from previous runs.
- **Python 3.9 Start Menu entries vanished** — an older version of this script ran the bundle in Modify mode with `Shortcuts=0`. Put them back with
  `.\python-3.9.13.exe /passive Shortcuts=1 Include_test=1` from the payload folder.
- **Symbol / DIA complaints** — re-register the DIA dll:
  `regsvr32 "C:\Program Files (x86)\Common Files\Microsoft Shared\VC\msdia140.dll"`
  (check `C:\Program Files\...` too; the Windows Kits location varies by VM).
- **`python` resolves to the wrong version** — open a new terminal so the updated
  machine `PATH` is picked up. Interpreter choice inside WinDBG is controlled by
  `!py -<version>`, not by `PATH`.
- **Legacy mona v2 stopped working** — expected. pykd-ext 2.0.0.25 is
  incompatible with pykd 0.2.0.x. The old files are next to the new ones with a
  `.<timestamp>.bak` suffix.
- **64-bit assembly fails** — install `keystone-engine` for that interpreter;
  `windbglib.py` falls back to a small built-in opcode cache without it.
- **`offline/<file> failed verification`** — the local copy is truncated, an HTML
  error page, or (with LFS configured but not pulled) a pointer stub. Run
  `git lfs pull`, or delete the file and let it re-download.

## Credits

All the real work is Corelan's:

- [corelan/mona3](https://github.com/corelan/mona3) — mona v3
- [corelan/CorelanTraining](https://github.com/corelan/CorelanTraining) —
  pykd-ext builds, runtimes, and the upstream `CorelanPyKDInstall.ps1` (use that
  one if your VM has internet)

These scripts are a repackaging for offline / RDP-share deployment, based on the
original mona v2 install scripts from
[epi052/osed-scripts](https://github.com/epi052/osed-scripts).
