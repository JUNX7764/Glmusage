import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UPDATE = ROOT / "scripts" / "update.sh"
RELEASE = ROOT / "scripts" / "release.sh"
BUILD = ROOT / "build.sh"
CHECK_KEYCHAIN = ROOT / "scripts" / "check-keychain-release.sh"
TEST_SIGNER = "ab" * 20
TEST_CDHASH = "cd" * 20


def setting(name, source=UPDATE):
    match = re.search(rf'^{name}="?([^"\n]+)"?$', source.read_text(), re.MULTILINE)
    if not match:
        raise AssertionError(f"missing {name} in {source}")
    return match.group(1)


REPO = setting("REPO")
APP_NAME = setting("APP_NAME")
EXECUTABLE = setting("EXECUTABLE")
LABEL = setting("LABEL")
NEEDS_PEAK_TEST = setting("NEEDS_PEAK_TEST", RELEASE) == "1"
OTHER_LABELS = {"com.local.codex-usage", "com.local.glm-usage", "com.local.kimi-usage"} - {LABEL}


class ScriptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name).resolve()
        self.home = self.base / "home"
        self.apps = self.home / "Applications"
        self.apps.mkdir(parents=True)
        self.bin = self.base / "mock-bin"
        self.bin.mkdir()
        self.log = self.base / "commands.log"
        self.log.write_text("")
        self.state = self.base / "process.state"
        self.unhealthy_marker = self.base / "unhealthy.once"
        self.real_cp = shutil.which("cp")
        self.real_mv = shutil.which("mv")
        self._write_mocks()
        zip_url = f"https://github.com/{REPO}/releases/download/v2.0.0/{EXECUTABLE}.zip"
        releases = [{
            "tag_name": "v2.0.0", "draft": False, "prerelease": False,
            "assets": [
                {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
                {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"},
            ],
        }]
        self.env = os.environ.copy()
        self.env.update({
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "MOCK_LOG": str(self.log),
            "MOCK_STATE": str(self.state),
            "MOCK_UNHEALTHY_MARKER": str(self.unhealthy_marker),
            "MOCK_ORIGIN_REPO": REPO,
            "MOCK_APP_NAME": APP_NAME,
            "MOCK_APP_LEAF": TEST_SIGNER,
            "MOCK_XPC_LEAF": TEST_SIGNER,
            "MOCK_XPC_HASH": TEST_CDHASH,
            "MOCK_RELEASES_JSON": json.dumps(releases),
            "REAL_CP": self.real_cp,
            "REAL_MV": self.real_mv,
        })

    def tearDown(self):
        self.tmp.cleanup()

    def _mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\n" + body)
        path.chmod(0o755)

    def _write_mocks(self):
        self._mock("mktemp", r'''
echo "mktemp $*" >> "$MOCK_LOG"
if [ "${MOCK_MKTEMP_STAGE_FAIL:-0}" = 1 ]; then
    case "$*" in *".${MOCK_APP_NAME}.update."*) exit 46 ;; esac
fi
# macOS 上无模板的 mktemp -d 可忽略 TMPDIR，强制留在隔离的测试根目录中。
if [ "$#" = 1 ] && [ "$1" = "-d" ]; then exec /usr/bin/mktemp -d "$HOME/tmp.XXXXXXXX"; fi
exec /usr/bin/mktemp "$@"
''')
        self._mock("curl", r'''
echo "curl $*" >> "$MOCK_LOG"
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
if [ "${MOCK_CURL_RELEASE_FAIL:-0}" = 1 ]; then
    case "$out" in *releases.json) exit 7 ;; esac
fi
if [ "${MOCK_CURL_DOWNLOAD_FAIL:-0}" = 1 ]; then
    case "$out" in *"$MOCK_EXECUTABLE".zip) exit 7 ;; esac
fi
case "$out" in
    *releases.json)
        printf '%s' "$MOCK_RELEASES_JSON" > "$out"
        ;;
    *.sha256)
        if [ "${MOCK_SHA256_WRONG_FILE:-0}" = 1 ]; then
            (cd "$(dirname "$out")" && /usr/bin/shasum -a 256 releases.json > "$out")
        elif [ "${MOCK_SHA256_BAD:-0}" = 1 ]; then
            printf '%064d  %s\n' 0 "GlmUsage.zip" > "$out"
        else
            (cd "$(dirname "$out")" && /usr/bin/shasum -a 256 "$(basename "${out%.sha256}")" > "$out")
        fi
        ;;
    *) : > "$out" ;;
esac
''')
        self._mock("unzip", r'''
echo "unzip $*" >> "$MOCK_LOG"
if [ "${MOCK_UNZIP_FAIL:-0}" = 1 ]; then exit 48; fi
if [ "$1" = "-t" ]; then exit 0; fi
dest=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-d" ]; then dest="$2"; shift 2; else shift; fi
done
"$REAL_CP" -R "$MOCK_PAYLOAD" "$dest/"
''')
        # 本地构建失败场景只走 ad-hoc，不能查询测试机真实签名身份。
        self._mock("security", "exit 0\n")
        self._mock("codesign", r'''
echo "codesign $*" >> "$MOCK_LOG"
if [ "${MOCK_CODESIGN_FAIL:-0}" = 1 ]; then
    case " $* " in *" --sign "*) exit 41 ;; esac
fi
if [ "${MOCK_CODESIGN_VERIFY_FAIL:-0}" = 1 ]; then
    case " $* " in *" --verify "*) exit 47 ;; esac
fi
if [ "${MOCK_STAGE_SIGNATURE_FAIL:-0}" = 1 ]; then
    case "${!#}" in *"/new/"*.app) exit 47 ;; esac
fi
if [ "$3" = "-R" ]; then
    case "${!#}" in
        *.xpc) id=com.local.glm-usage.keychain; leaf="$MOCK_XPC_LEAF" ;;
        *.app) id=com.local.glm-usage; leaf="$MOCK_APP_LEAF" ;;
        *) exit 45 ;;
    esac
    [ "$4" = "=identifier \"$id\" and certificate leaf = H\"$leaf\"" ] || exit 45
elif [ "$1" = "--display" ]; then
    case "${!#}" in *.xpc) echo "CDHash=$MOCK_XPC_HASH" >&2 ;; *) exit 46 ;; esac
fi
exit 0
''')
        self._mock("launchctl", r'''
echo "launchctl $*" >> "$MOCK_LOG"
case "$1" in
    print)
        [ "${MOCK_AGENT_ACTIVE:-0}" = 1 ] || [ -e "$MOCK_STATE.job" ] || exit 1
        printf "\tprogram = %s\n" "${MOCK_LOADED_BINARY:-$MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE}"
        ;;
    bootout)
        if [ "${MOCK_BOOTOUT_FAIL:-0}" = 1 ]; then exit 42; fi
        rm -f "$MOCK_STATE" "$MOCK_STATE.job"
        ;;
    bootstrap)
        # 注册成功与进程稳定驻留是两件事；已注册的同名任务不能再次 bootstrap。
        if [ "${MOCK_BOOTSTRAP_FAIL:-0}" = 1 ] || [ -e "$MOCK_STATE.job" ]; then exit 49; fi
        : > "$MOCK_STATE.job"
        if [ "${MOCK_UNHEALTHY_ONCE:-0}" = 1 ] && [ ! -e "$MOCK_UNHEALTHY_MARKER" ]; then
            : > "$MOCK_UNHEALTHY_MARKER"
            exit 0
        fi
        : > "$MOCK_STATE"
        ;;
esac
''')
        self._mock("open", r'''
echo "open $*" >> "$MOCK_LOG"
if [ "$1" = "-R" ]; then exit 0; fi
: > "$MOCK_STATE"
''')
        self._mock("ps", r'''
if [ -e "$MOCK_STATE" ]; then echo "99999 $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"; fi
if [ "${MOCK_OTHER_COPY:-0}" = 1 ]; then echo "99998 /other/${MOCK_APP_NAME}/Contents/MacOS/$MOCK_EXECUTABLE"; fi
''')
        self._mock("pgrep", '[ -e "$MOCK_STATE" ]\n')
        self._mock("pkill", 'echo "pkill $*" >> "$MOCK_LOG"\nrm -f "$MOCK_STATE"\n')
        self._mock("sleep", "exit 0\n")
        self._mock("cp", r'''
echo "cp $*" >> "$MOCK_LOG"
if [ "${MOCK_CP_FAIL:-0}" = 1 ]; then
    case "$*" in *"/new/"*) exit 43 ;; esac
fi
exec "$REAL_CP" "$@"
''')
        self._mock("mv", r'''
echo "mv $*" >> "$MOCK_LOG"
if [ "${MOCK_MV_SWAP_FAIL:-0}" = 1 ]; then
    case "$1" in *"/new/"*) exit 44 ;; esac
fi
exec "$REAL_MV" "$@"
''')
        self._mock("git", r'''
echo "git $*" >> "$MOCK_LOG"
if [ "$1" = "-C" ]; then shift 2; fi
case "$1" in
    status|ls-files)
        if [ "${MOCK_REAL_INPUTS:-0}" = 1 ]; then exec /usr/bin/git "$@"; fi
        if [ "$1" = status ]; then printf %s "${MOCK_DIRTY:-}"; fi
        exit 0 ;;
    diff|fetch|tag) exit 0 ;;
    push) exit "${MOCK_GIT_PUSH_FAIL:-0}" ;;
    remote)
        if [[ " $* " == *" --push "* ]] && [ -n "${MOCK_PUSH_URLS:-}" ]; then
            printf '%s\n' "$MOCK_PUSH_URLS"
        else
            echo "https://github.com/${MOCK_ORIGIN_REPO}.git"
        fi
        exit 0 ;;
    describe) echo "v9.9.9"; exit 0 ;;
    rev-parse)
        case " $* " in *" -q "*"refs/tags/"*) exit 1 ;; esac
        echo "deadbeef"
        exit 0
        ;;
esac
exit 0
''')
        self._mock("gh", r'''
echo "gh $*" >> "$MOCK_LOG"
if [ "$1 $2" = "release view" ]; then
    if [ -n "${MOCK_RELEASE_ERROR:-}" ]; then echo "$MOCK_RELEASE_ERROR" >&2; exit 1; fi
    if [ "${MOCK_RELEASE_EXISTS:-0}" != 1 ]; then echo 'release not found' >&2; exit 1; fi
    if [ -n "${MOCK_RELEASE_DATA:-}" ]; then
        printf '%s\n' "$MOCK_RELEASE_DATA"
    else
        printf '{"tagName":"v9.9.9","isDraft":false,"isPrerelease":false,"body":"%s","assets":[]}\n' "${MOCK_RELEASE_BODY:-版本说明}"
    fi
fi
exit 0
''')
        self._mock("hdiutil", r'''
echo "hdiutil $*" >> "$MOCK_LOG"
if [ "$1" = "create" ]; then : > "${!#}"; fi
exit 0
''')
        self._mock("ditto", 'echo "ditto $*" >> "$MOCK_LOG"\n: > "${!#}"\n')
        self._mock("swiftc", r'''
echo "swiftc $*" >> "$MOCK_LOG"
out=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; else shift; fi
done
printf '#!/bin/bash\nexit 0\n' > "$out"
chmod +x "$out"
''')

    def make_app(self, parent, version, marker):
        app = parent / APP_NAME
        binary = app / "Contents" / "MacOS" / EXECUTABLE
        resources = app / "Contents" / "Resources"
        binary.parent.mkdir(parents=True)
        resources.mkdir(parents=True)
        info = {
            "CFBundleExecutable": EXECUTABLE,
            "CFBundleIdentifier": LABEL,
            "CFBundleShortVersionString": version.lstrip("v"),
            "CFBundleVersion": version.lstrip("v"),
            "CUBuildVersion": version,
        }
        with (app / "Contents" / "Info.plist").open("wb") as handle:
            plistlib.dump(info, handle)
        binary.write_text(r'''#!/bin/bash
case "${1:-}" in
    --keychain-service-test)
        echo "service-handshake" >> "$MOCK_LOG"
        [ "${MOCK_HANDSHAKE_FAIL:-0}" = 1 ] && exit 53
        ;;
    --self-test)
        echo "self-test" >> "$MOCK_LOG"
        [ "${MOCK_SELF_TEST_FAIL:-0}" = 1 ] && exit 51
        ;;
    --peak-test)
        echo "peak-test" >> "$MOCK_LOG"
        [ "${MOCK_PEAK_TEST_FAIL:-0}" = 1 ] && exit 52
        ;;
esac
exit 0
''')
        binary.chmod(0o755)
        (resources / "marker").write_text(marker)
        return app

    def log_lines(self):
        return self.log.read_text().splitlines()

    def marker(self, app):
        return (app / "Contents" / "Resources" / "marker").read_text()

    def prepare_update(self):
        installed = self.make_app(self.apps, "v1.0.0", "old")
        payload = self.make_app(self.base / "payload", "v2.0.0", "new")
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.parent.mkdir(parents=True)
        with plist.open("wb") as handle:
            plistlib.dump({"Label": LABEL, "ProgramArguments": [str(installed / "Contents" / "MacOS" / EXECUTABLE)]}, handle)
        self.state.write_text("old process")
        self.env.update({"MOCK_AGENT_ACTIVE": "1", "MOCK_PAYLOAD": str(payload), "MOCK_TARGET": str(installed), "MOCK_EXECUTABLE": EXECUTABLE})
        return installed

    def run_update(self, installed=None, **overrides):
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(UPDATE), "v2.0.0", str(installed or self.apps / APP_NAME)], env=env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )

    def test_update_dialog_only_after_switch_and_previous_process_exit(self):
        # Execute the actual embedded wrapper with a failed fixture and no AppleScript.
        source = (ROOT / "Sources" / "GLMUpdates.swift").read_text()
        wrapper = textwrap.dedent(source.split('let wrapperText = """\n', 1)[1].split('"""', 1)[0])
        self.assertEqual(wrapper.count("/usr/bin/osascript"), 1)
        self._mock("dialog-probe", 'printf "dialog\\n" >> "$MOCK_LOG"\n')
        wrapper = wrapper.replace("/usr/bin/osascript", "dialog-probe")
        script = self.base / "run.sh"
        script.write_text(wrapper)
        subprocess.run(["/bin/bash", "-n", str(script)], check=True)
        old = subprocess.Popen(["/usr/bin/true"])
        old.wait()
        cases = [("!! /tmp/4/5/other", old.pid, False),
                 ("==> 3/5 stage", old.pid, False),
                 ("==> 4/5 switch", os.getpid(), False),
                 ("==> 4/5 switch", old.pid, True)]
        for i, (line, pid, notify) in enumerate(cases):
            with self.subTest(line=line, notify=notify):
                directory = self.base / f"failed-{i}"
                directory.mkdir()
                (directory / "update.sh").write_text('echo "$STAGE"\necho "!! fixture"\nexit 1\n')
                self.log.write_text("")
                proc = subprocess.run(["/bin/bash", str(script), str(directory), "v2.0.0", str(self.apps), str(pid)],
                                      env=dict(self.env, STAGE=line), timeout=5)
                self.assertEqual(proc.returncode, 1)
                self.assertEqual((directory / "result").read_text(), "1")
                self.assertEqual(self.log_lines().count("dialog"), int(notify))

    def test_update_uses_only_own_label_and_cleans_up(self):
        installed = self.prepare_update()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        for line in launch_lines:
            self.assertIn(LABEL, line)
            for other in OTHER_LABELS:
                self.assertNotIn(other, line)
        self.assertFalse(any(self.apps.glob(f".{APP_NAME}.update.*")))
        self.assertTrue(self.state.exists())

    def test_progress_mode_keeps_verified_update_flow(self):
        installed = self.prepare_update()
        progress = self.base / "download-progress"
        result = self.run_update(UPDATE_PROGRESS_FILE=str(progress))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertTrue(progress.exists())
        self.assertTrue(any("--progress-bar" in line for line in self.log_lines() if line.startswith("curl")))

    def test_update_skips_empty_latest_release(self):
        installed = self.prepare_update()
        zip_url = f"https://github.com/{REPO}/releases/download/v2.0.0/{EXECUTABLE}.zip"
        releases = [
            {"tag_name": "v3.0.0", "draft": False, "prerelease": False, "assets": []},
            {
                "tag_name": "v2.0.0", "draft": False, "prerelease": False,
                "assets": [
                    {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
                    {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"},
                ],
            },
        ]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertIn("下载 v2.0.0", result.stdout)
        curls = [line for line in self.log_lines() if line.startswith("curl")]
        self.assertTrue(any(zip_url in line for line in curls))
        self.assertFalse(any("releases/latest/download" in line for line in curls))

    def test_duplicate_release_assets_preserve_old_app_and_service(self):
        installed = self.prepare_update()
        releases = json.loads(self.env["MOCK_RELEASES_JSON"])
        releases[0]["assets"].append(releases[0]["assets"][0])
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_no_complete_release_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        releases = [{"tag_name": "v3.0.0", "draft": False, "prerelease": False, "assets": []}]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("没有找到 ZIP 和 SHA256 齐全", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def _kill_shim_env(self):
        # mock 的 ps 以状态文件代替真实进程，用 BASH_ENV 注入 kill shim 让
        # stop_target 的 kill 移除状态文件（kill 是内建命令无法走 PATH mock）
        killshim = self.base / "kill-env.sh"
        killshim.write_text(f'kill() {{ echo "kill $*" >> "{self.log}"; rm -f "{self.state}"; return 0; }}\n')
        return {"BASH_ENV": str(killshim)}

    def test_update_without_preference_or_job_stops_and_starts_via_open(self):
        # 偏好缺失 + job 未加载（两者皆无）→ 用户意图无记录不猜测，走 open -n
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.unlink()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", **self._kill_shim_env())
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        opens = [line for line in self.log_lines() if line.startswith("open ")]
        self.assertTrue(any(" -n " in line for line in opens))
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertFalse(any("bootout" in line or "bootstrap" in line for line in launch_lines))
        self.assertTrue(self.state.exists())

    def test_plist_preference_without_loaded_job_bootstraps(self):
        # 偏好存在 + job 未加载 → 按偏好接管：bootstrap 拉起（旧实现走 open -n，会失败）
        installed = self.prepare_update()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", **self._kill_shim_env())
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        self.assertFalse(any("bootout" in line for line in launch_lines))
        self.assertTrue(self.state.exists())
        # 偏好文件未被改动（指向本副本的既有定义原样保留）
        with (self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist").open("rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["ProgramArguments"],
                         [str(installed / "Contents" / "MacOS" / EXECUTABLE)])

    def test_loaded_job_without_preference_restores_plist_and_bootstraps(self):
        # 偏好缺失 + job 曾加载（旧版关开关只删 plist 的遗留状态）→ 保守保留托管语义：
        # 恢复同款 plist → bootout 解除 → bootstrap 接管拉回（旧实现直接中止）
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.unlink()
        result = self.run_update(MOCK_AGENT_ACTIVE="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        self.assertTrue(self.state.exists())
        # 恢复的 plist 与 App 开关写入的定义同款：指向本副本、RunAtLoad、KeepAlive 非正常退出才复活
        self.assertTrue(plist.exists())
        with plist.open("rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["ProgramArguments"],
                         [str(installed / "Contents" / "MacOS" / EXECUTABLE)])
        self.assertTrue(info["RunAtLoad"])
        self.assertEqual(info["KeepAlive"], {"SuccessfulExit": False})
        for line in launch_lines:
            self.assertIn(LABEL, line)
            for other in OTHER_LABELS:
                self.assertNotIn(other, line)

    def test_loaded_job_without_preference_escapes_special_xml_chars_in_plist(self):
        # 路径含 XML 特殊字符（& < > '）时恢复的 plist 必须经过转义并可通过 plistlib / plutil 校验
        special_dir = self.base / "Apps & <Test> 'Quote'"
        installed = self.make_app(special_dir, "v1.0.0", "old")
        payload = self.make_app(self.base / "payload-special", "v2.0.0", "new")
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        self.state.write_text("old process")
        result = self.run_update(
            installed=installed,
            MOCK_AGENT_ACTIVE="1",
            MOCK_PAYLOAD=str(payload),
            MOCK_TARGET=str(installed),
            MOCK_EXECUTABLE=EXECUTABLE,
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertTrue(plist.exists())
        lint = subprocess.run(["/usr/bin/plutil", "-lint", str(plist)], capture_output=True, text=True, check=False)
        self.assertEqual(lint.returncode, 0, lint.stdout + lint.stderr)
        with plist.open("rb") as handle:
            info = plistlib.load(handle)
        self.assertEqual(info["ProgramArguments"], [str(installed / "Contents" / "MacOS" / EXECUTABLE)])

    def test_update_polls_until_delayed_old_process_exits(self):
        # 模拟旧进程退场耗时（applicationWillTerminate 写盘排空等）：收到 kill 后前 3 次 ps 仍在，
        # 第 4 次才退场；轮询等待必须成功换包而不被单次检查误杀
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        plist.unlink()
        countdown = self.base / "exit.countdown"
        killshim = self.base / "kill-delayed-env.sh"
        killshim.write_text(f'kill() {{ echo "kill $*" >> "{self.log}"; echo 3 > "{countdown}"; return 0; }}\n')
        self._mock("ps", f'''
if [ -e "{countdown}" ]; then
    n="$(cat "{countdown}")"
    if [ "$n" -gt 0 ]; then
        echo $((n - 1)) > "{countdown}"
        echo "99999 $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"
    else
        rm -f "{countdown}" "$MOCK_STATE"
    fi
elif [ -e "$MOCK_STATE" ]; then
    echo "99999 $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"
fi
if [ "${{MOCK_OTHER_COPY:-0}}" = 1 ]; then echo "99998 /other/${{MOCK_APP_NAME}}/Contents/MacOS/$MOCK_EXECUTABLE"; fi
''')
        self._mock("sleep", 'echo "sleep $*" >> "$MOCK_LOG"\nexit 0\n')
        result = self.run_update(MOCK_AGENT_ACTIVE="0", BASH_ENV=str(killshim))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        poll_sleeps = [line for line in self.log_lines() if line == "sleep 0.2"]
        self.assertGreaterEqual(len(poll_sleeps), 3, self.log_lines())

    def test_release_api_failure_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_RELEASE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("Release 信息获取失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_release_download_failure_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_DOWNLOAD_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("发布包下载失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_foreign_bundle_id_is_rejected_before_staging(self):
        installed = self.prepare_update()
        payload = self.make_app(self.base / "payload-foreign", "v2.0.0", "foreign")
        info_path = payload / "Contents" / "Info.plist"
        with info_path.open("rb") as handle:
            info = plistlib.load(handle)
        info["CFBundleIdentifier"] = "com.evil.other"
        with info_path.open("wb") as handle:
            plistlib.dump(info, handle)
        self.env["MOCK_PAYLOAD"] = str(payload)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("Bundle Identifier", result.stdout)
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))

    def test_sha256_mismatch_aborts_before_any_replacement(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SHA256_BAD="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("SHA256", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_checksum_must_describe_the_zip_itself(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SHA256_WRONG_FILE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("SHA256", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith(("unzip ", "self-test", "launchctl bootout ")) for line in self.log_lines()))

    def test_staged_copy_reverified_before_stopping_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_STAGE_SIGNATURE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("暂存后的应用", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        self.assertFalse(any(line.startswith(("launchctl bootout ", "mv ")) for line in self.log_lines()))

    def test_foreign_target_identity_rejected_before_download(self):
        installed = self.prepare_update()
        info = installed / "Contents" / "Info.plist"
        info.write_bytes(plistlib.dumps({**plistlib.loads(info.read_bytes()), "CFBundleIdentifier": "other.app"}))
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("当前应用身份", result.stdout)
        self.assertFalse(any(line.startswith(("curl ", "launchctl ")) for line in self.log_lines()))

    def test_translocated_install_aborts_before_network(self):
        translocated = self.base / "trans" / "AppTranslocation" / "51B81EF9-6DC0-4347-A923-59C0F946670D" / "d"
        installed = self.make_app(translocated, "v1.0.0", "old")
        result = self.run_update(installed=installed)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("App Translocation", result.stdout)
        self.assertIn("应用程序", result.stdout)
        self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))
        self.assertEqual(self.marker(installed), "old")

    def test_staging_failure_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("暂存新版本失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any(line.startswith("pkill") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_staging_mktemp_failure_preserves_old_app_and_reports(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_MKTEMP_STAGE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("暂存目录", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_unzip_failure_reports_and_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_UNZIP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("解压失败", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_signature_verify_failure_aborts_before_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CODESIGN_VERIFY_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("签名校验未通过", result.stdout)
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_new_app_self_test_failure_aborts_before_staging(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SELF_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("离线自检未通过", result.stdout)
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_bootstrap_failure_rolls_back_and_reports(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTSTRAP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("LaunchAgent 加载失败", result.stdout)

    def test_swap_failure_restores_old_app_and_restarts(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_MV_SWAP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("移入安装位置失败", result.stdout)
        self.assertTrue(self.state.exists())
        self.assertTrue(any("bootstrap" in line for line in self.log_lines()))

    def test_unhealthy_new_app_rolls_back_and_restarts_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_UNHEALTHY_ONCE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        bootstraps = [line for line in self.log_lines() if "bootstrap" in line]
        self.assertEqual(len(bootstraps), 2)

    def test_changing_pid_does_not_pass_health_check(self):
        installed = self.prepare_update()
        self._mock("ps", r'''
if [ -e "$MOCK_STATE" ]; then
    pid=99999
    if [ "$(cat "$MOCK_TARGET/Contents/Resources/marker")" = new ]; then
        pid="$(cat "$MOCK_STATE.pid" 2>/dev/null || echo 99000)"
        echo "$((pid+1))" > "$MOCK_STATE.pid"
    fi
    echo "$pid $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"
fi
''')
        result = self.run_update(**self._kill_shim_env())
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("启动后未稳定驻留", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())

    def test_old_process_timeout_does_not_spawn_another_copy(self):
        installed = self.prepare_update()
        shim = self.base / "ignore-stop.sh"
        shim.write_text('kill() { return 0; }\n')
        result = self.run_update(MOCK_AGENT_ACTIVE="0", BASH_ENV=str(shim))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("旧进程仍未退出", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(s.startswith(("open ", "launchctl bootstrap ")) for s in self.log_lines()))

    def test_unhealthy_first_bootstrap_unloads_job_before_rollback_restart(self):
        # 首次启动只写 plist；尚未重新登录时的更新会首次注册这个任务。
        installed = self.prepare_update()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", MOCK_UNHEALTHY_ONCE="1",
                                 **self._kill_shim_env())
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("启动后未稳定驻留", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists(), result.stdout)
        actions = [line.split()[1] for line in self.log_lines()
                   if line.startswith(("launchctl bootstrap ", "launchctl bootout "))]
        self.assertEqual(actions, ["bootstrap", "bootout", "bootstrap"])

    def test_rollback_does_not_unload_a_job_pointing_to_another_copy(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", MOCK_UNHEALTHY_ONCE="1",
                                 MOCK_LOADED_BINARY="/other/GlmUsage", **self._kill_shim_env())
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("启动后未稳定驻留", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_rollback_after_bootstrap_failure_does_not_bootout_again(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTSTRAP_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        bootouts = [line for line in self.log_lines() if "bootout" in line]
        self.assertEqual(len(bootouts), 1)  # 只卸载原来已加载的旧任务

    def test_bootout_failure_does_not_replace_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTOUT_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))

    def test_wrong_payload_version_is_rejected(self):
        installed = self.prepare_update()
        with (self.base / "payload" / APP_NAME / "Contents" / "Info.plist").open("rb") as f:
            info = plistlib.load(f)
        info["CUBuildVersion"] = "v3.0.0"
        with (self.base / "payload" / APP_NAME / "Contents" / "Info.plist").open("wb") as f:
            plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_downgrade_and_other_copy_are_rejected(self):
        installed = self.prepare_update()
        info_path = installed / "Contents" / "Info.plist"
        with info_path.open("rb") as f: info = plistlib.load(f)
        info["CUBuildVersion"] = "v3.0.0"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        info["CUBuildVersion"] = "v1.0.0"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update(MOCK_OTHER_COPY="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_agent_pointing_elsewhere_is_rejected(self):
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        with plist.open("wb") as f: plistlib.dump({"ProgramArguments": ["/other/GlmUsage"]}, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_target_release_cannot_point_to_other_tag_assets(self):
        installed = self.prepare_update()
        zip_url = f"https://github.com/{REPO}/releases/download/v3.0.0/{EXECUTABLE}.zip"
        releases = [{"tag_name": "v2.0.0", "draft": False, "prerelease": False, "assets": [
            {"name": f"{EXECUTABLE}.zip", "browser_download_url": zip_url},
            {"name": f"{EXECUTABLE}.zip.sha256", "browser_download_url": zip_url + ".sha256"}]}]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_update_peak_failure_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_PEAK_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("峰值自检未通过", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_loaded_agent_mismatch_rejected_even_when_plist_matches(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_LOADED_BINARY="/other/GlmUsage")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("已加载的 LaunchAgent", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_agent_label_and_program_must_match_the_same_app(self):
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        original = plistlib.loads(plist.read_bytes())
        for delta in [{"Label": "other.label"}, {"Program": "/other/GlmUsage"}]:
            with self.subTest(delta=delta):
                plist.write_bytes(plistlib.dumps({**original, **delta}))
                result = self.run_update()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("LaunchAgent", result.stdout)
                self.assertEqual(self.marker(installed), "old")
                self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def prepare_release(self):
        project = self.base / "release-project"
        (project / "scripts").mkdir(parents=True)
        (project / "release-notes").mkdir()
        (project / "release-notes" / "v9.9.9.md").write_text("版本说明\n")
        shutil.copy2(RELEASE, project / "scripts" / "release.sh")
        shutil.copy2(CHECK_KEYCHAIN, project / "scripts" / CHECK_KEYCHAIN.name)
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        (project / "KeychainService").mkdir()
        (project / "KeychainService" / "Release.cdhash").write_text(TEST_CDHASH + "\n")
        template = self.make_app(self.base / "release-template", "v9.9.9", "release")
        self.release_info = template / "Contents" / "Info.plist"
        info = plistlib.loads(self.release_info.read_bytes())
        info["GLMKeychainSigner"] = TEST_SIGNER.upper()
        self.release_info.write_bytes(plistlib.dumps(info))
        self.xpc = template / "Contents" / "XPCServices" / "GlmUsageKeychain.xpc"
        (self.xpc / "Contents").mkdir(parents=True)
        (self.xpc / "Contents" / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": LABEL + ".keychain", "GLMKeychainSigner": TEST_SIGNER,
        }))
        build = project / "build.sh"
        build.write_text(f'''#!/bin/bash
echo "build" >> "$MOCK_LOG"
"$REAL_CP" -R "{template}" "{project / APP_NAME}"
''')
        build.chmod(0o755)
        return project

    def run_release(self, project, **overrides):
        env = self.env.copy()
        env.update(overrides)
        return subprocess.run(
            ["bash", str(project / "scripts" / "release.sh"), "v9.9.9"],
            cwd=project, env=env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )

    def test_release_tests_and_assets_precede_remote_push(self):
        project = self.prepare_release()
        result = self.run_release(project)
        self.assertEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        push = next(i for i, line in enumerate(lines) if line.startswith("git push"))
        self.assertEqual(lines[push], "git push --no-follow-tags origin refs/tags/v9.9.9:refs/tags/v9.9.9")
        self.assertLess(lines.index("build"), push)
        self.assertLess(lines.index("service-handshake"), push)
        self.assertLess(lines.index("self-test"), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("codesign --verify")), push)
        for identifier in (LABEL, LABEL + ".keychain"):
            check = next(i for i, line in enumerate(lines) if f'-R =identifier "{identifier}"' in line)
            self.assertLess(check, lines.index("self-test"))
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("codesign --display")), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("unzip -t")), push)
        if NEEDS_PEAK_TEST:
            self.assertLess(lines.index("peak-test"), push)
        gh_line = next(line for line in lines if line.startswith("gh release create"))
        self.assertIn(f"{EXECUTABLE}.zip.sha256", gh_line)
        self.assertIn("--notes-file", gh_line)

    def assert_keychain_blocks_release(self, project, **env):
        result = self.run_release(project, **env)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        self.assertIn("build", lines)
        self.assertFalse(any(line.startswith(("self-test", "hdiutil create", "git push", "gh release create",
                                             "gh release upload")) for line in lines), lines)
        return result.stdout

    def test_changed_keychain_component_blocks_release(self):
        output = self.assert_keychain_blocks_release(self.prepare_release(), MOCK_XPC_HASH="01" * 20)
        self.assertIn("指纹已改变", output)

    def test_keychain_signer_mismatch_or_adhoc_blocks_release(self):
        project = self.prepare_release()
        for target in ("MOCK_XPC_LEAF", "MOCK_APP_LEAF"):
            for leaf in ("23" * 20, ""):
                with self.subTest(target=target, leaf=leaf):
                    self.assertIn("签名身份", self.assert_keychain_blocks_release(project, **{target: leaf}))

    def test_pin_must_be_exactly_one_lowercase_hash(self):
        project = self.prepare_release()
        pin = project / "KeychainService" / "Release.cdhash"
        for value in ("", TEST_CDHASH.upper(), TEST_CDHASH[:-1], TEST_CDHASH + "\n\n", TEST_CDHASH + "\n" + TEST_CDHASH):
            with self.subTest(value=value):
                pin.write_text(value)
                self.assertIn("基准指纹", self.assert_keychain_blocks_release(project))

    def test_wrong_xpc_identifier_blocks_release(self):
        project = self.prepare_release()
        info = self.xpc / "Contents" / "Info.plist"
        data = plistlib.loads(info.read_bytes())
        data["CFBundleIdentifier"] = "com.local.other"
        info.write_bytes(plistlib.dumps(data))
        self.assertIn("Bundle ID", self.assert_keychain_blocks_release(project))

    def test_inconsistent_declared_keychain_signer_blocks_release(self):
        project = self.prepare_release()
        data = plistlib.loads(self.release_info.read_bytes())
        data["GLMKeychainSigner"] = "67" * 20
        self.release_info.write_bytes(plistlib.dumps(data))
        self.assertIn("声明的签名身份不一致", self.assert_keychain_blocks_release(project))

    def test_malformed_keychain_signer_blocks_release(self):
        project = self.prepare_release()
        info = self.xpc / "Contents" / "Info.plist"
        data = plistlib.loads(info.read_bytes())
        data["GLMKeychainSigner"] = TEST_SIGNER + '" or always'
        info.write_bytes(plistlib.dumps(data))
        self.assertIn("签名标识格式", self.assert_keychain_blocks_release(project))

    def test_missing_xpc_blocks_release(self):
        project = self.prepare_release()
        self.xpc.rename(self.base / "outside.xpc")
        self.assertIn("缺少内置钥匙串组件", self.assert_keychain_blocks_release(project))

    def test_failed_service_handshake_blocks_release(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_HANDSHAKE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("service-handshake", self.log_lines())
        self.assertFalse(any(line.startswith(("git push", "gh release create", "gh release upload")) for line in self.log_lines()))

    def test_missing_or_empty_notes_block_release(self):
        # prepare_release 的 mkdir 不幂等，项目只建一次，两种说明内容在同一项目上轮换
        project = self.prepare_release()
        notes = project / "release-notes" / "v9.9.9.md"
        for content in (None, "   \n"):
            if content is None: notes.unlink()
            else: notes.write_text(content)
            result = self.run_release(project)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(any("git tag" in line or "git push" in line for line in self.log_lines()))

    def test_mismatched_existing_notes_block_release(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_BODY="不一致")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("git tag" in line or "git push" in line for line in self.log_lines()))

    @staticmethod
    def release_metadata(names, draft=False, digest=None):
        return json.dumps({
            "body": "版本说明", "isDraft": draft, "isPrerelease": False, "tagName": "v9.9.9",
            "assets": [{"name": EXECUTABLE + suffix, "size": 1, "state": "uploaded",
                        "digest": digest} for suffix in names],
        })

    def test_complete_published_release_is_noop(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_DATA=self.release_metadata(
            [".dmg", ".zip", ".zip.sha256"]))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release create", "gh release upload"))
                             for s in self.log_lines()))

    def test_partial_published_release_is_not_modified(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_DATA=self.release_metadata([".zip"]))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("公开 Release 缺少附件", result.stdout)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release upload")) for s in self.log_lines()))

    def test_missing_assets_only_for_matching_draft(self):
        project = self.prepare_release()
        # The fixture's ditto makes an empty zip; use the actual shasum sidecar bytes.
        checksum = hashlib.sha256(b"").hexdigest() + "  " + EXECUTABLE + ".zip\n"
        digest = "sha256:" + hashlib.sha256(checksum.encode()).hexdigest()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1",
                                  MOCK_RELEASE_DATA=self.release_metadata([".zip.sha256"], True, digest))
        self.assertEqual(result.returncode, 0, result.stdout)
        upload = next(s for s in self.log_lines() if s.startswith("gh release upload"))
        self.assertIn(EXECUTABLE + ".dmg", upload)
        self.assertIn(EXECUTABLE + ".zip", upload)
        self.assertNotIn(".sha256", upload)
        self.assertNotIn("--clobber", upload)
        self.assertIn("未发布", result.stdout)

    def test_unverifiable_draft_assets_block_upload(self):
        project = self.prepare_release()
        for digest in (None, "sha256:" + "0" * 64):
            with self.subTest(digest=digest):
                result = self.run_release(project, MOCK_RELEASE_EXISTS="1",
                                          MOCK_RELEASE_DATA=self.release_metadata([".zip.sha256"], True, digest))
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertFalse(any(s.startswith(("gh release upload", "git push")) for s in self.log_lines()))

    def test_release_lookup_error_is_not_absence(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_ERROR="HTTP 503")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(s.startswith(("build", "git push", "gh release create")) for s in self.log_lines()))

    def test_untracked_input_blocks_build(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_DIRTY="?? Sources/LocalScratch.swift")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("干净检出", result.stdout)
        self.assertNotIn("build", self.log_lines())

    def test_ignored_swift_input_blocks_build(self):
        project = self.prepare_release()
        # A local ignore rule may hide a compiler input from git status.
        env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        for args in (["init", "-q"], ["add", "."], ["-c", "user.name=fixture", "-c", "user.email=q@example.invalid",
                                                       "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture"]):
            subprocess.run(["/usr/bin/git", *args], cwd=project, env=env, check=True)
        (project / ".git/info/exclude").write_text("LocalScratch.swift\n")
        src = project / "Sources" / "LocalScratch.swift"
        src.parent.mkdir(exist_ok=True)
        src.write_text("enum LocalScratch {}\n")
        result = self.run_release(project, MOCK_REAL_INPUTS="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("干净检出", result.stdout)
        self.assertNotIn("build", self.log_lines())

    def test_self_test_failure_blocks_push_release_and_cleans_local_tag(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_SELF_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        self.assertFalse(any(line.startswith("git push") for line in lines))
        self.assertFalse(any(line.startswith("gh release create") for line in lines))
        self.assertTrue(any("tag -d v9.9.9" in line for line in lines), lines)

    def test_peak_test_failure_blocks_remote_operations(self):
        if not NEEDS_PEAK_TEST:
            self.skipTest("this project has no peak test")
        project = self.prepare_release()
        result = self.run_release(project, MOCK_PEAK_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("gh release create") for line in self.log_lines()))

    def test_wrong_origin_is_rejected_before_tagging(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_ORIGIN_REPO="someone/other-repository")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_different_or_additional_push_target_stops_before_fetch(self):
        project = self.prepare_release()
        foreign = "https://github.com/someone/other-repository.git"
        for urls in [foreign, f"https://github.com/{REPO}.git\n{foreign}"]:
            with self.subTest(urls=urls):
                result = self.run_release(project, MOCK_PUSH_URLS=urls)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn("推送", result.stdout)
                self.assertFalse(any(line.startswith(("git fetch", "git tag", "git push", "gh release"))
                                     for line in self.log_lines()))

    def test_wrong_updater_label_is_rejected_before_tagging(self):
        project = self.prepare_release()
        updater = project / "scripts" / "update.sh"
        updater.write_text(updater.read_text().replace(f'LABEL="{LABEL}"', 'LABEL="com.local.wrong"'))
        result = self.run_release(project)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_codesign_failure_blocks_build(self):
        project = self.base / "build-project"
        (project / "scripts").mkdir(parents=True)
        shutil.copy2(BUILD, project / "build.sh")
        shutil.copy2(ROOT / "Info.plist", project / "Info.plist")
        shutil.copy2(ROOT / "AppIcon.icns", project / "AppIcon.icns")
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        (project / f"{EXECUTABLE}.swift").write_text("// swiftc is mocked\n")
        result = subprocess.run(
            ["bash", str(project / "build.sh")], cwd=project,
            env={**self.env, "MOCK_CODESIGN_FAIL": "1"}, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
        )
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("== 完成:", result.stdout)
        self.assertTrue(any("--sign" in line for line in self.log_lines()))


if __name__ == "__main__":
    unittest.main()
