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


def setting(name, source=UPDATE):
    match = re.search(rf'^{name}="?([^"\n]+)"?$', source.read_text(), re.MULTILINE)
    if not match:
        raise AssertionError(f"missing {name} in {source}")
    return match.group(1)


REPO = setting("REPO")
APP_NAME = setting("APP_NAME")
EXECUTABLE = setting("EXECUTABLE")
LABEL = setting("LABEL")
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
        self.bash_env = self.base / "bash_env"
        self.bash_env.write_text(
            'kill() {\n'
            '    if [ "${MOCK_KILL_INEFFECTIVE:-0}" = 1 ]; then return 0; fi\n'
            '    echo "kill $*" >> "$MOCK_LOG"\n'
            '    if [ "${MOCK_EXIT_AFTER_PS_CHECKS:-0}" -gt 0 ]; then\n'
            '        printf "%s\\n" "$MOCK_EXIT_AFTER_PS_CHECKS" > "$MOCK_EXIT_COUNTER"\n'
            '    else\n'
            '        rm -f "$MOCK_STATE"\n'
            '    fi\n'
            '}\n')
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
            "BASH_ENV": str(self.bash_env),
            "HOME": str(self.home),
            "PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin",
            "MOCK_LOG": str(self.log),
            "MOCK_STATE": str(self.state),
            "MOCK_UNHEALTHY_MARKER": str(self.unhealthy_marker),
            "MOCK_ORIGIN_REPO": REPO,
            "MOCK_APP_NAME": APP_NAME,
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
exec /usr/bin/mktemp "$@"
''')
        self._mock("curl", r'''
echo "curl $*" >> "$MOCK_LOG"
out=""
url=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift 2; continue; fi
    case "$1" in http*) url="$1" ;; esac
    shift
done
if [ -n "${MOCK_CURL_FAIL_URL_SUBSTR:-}" ] && [[ "$url" == *"$MOCK_CURL_FAIL_URL_SUBSTR"* ]]; then
    exit 50
fi
case "$out" in
    *releases.json)
        printf '%s' "$MOCK_RELEASES_JSON" > "$out"
        ;;
    *.sha256)
        if [ "${MOCK_SHA256_BAD:-0}" = 1 ]; then
            printf '%064d  %s\n' 0 "${MOCK_EXECUTABLE}.zip" > "$out"
        elif [ "${MOCK_CHECKSUM_WRONG_FILE:-0}" = 1 ]; then
            (cd "$(dirname "$out")" && /usr/bin/shasum -a 256 releases.json > "$out")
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
        self._mock("codesign", r'''
echo "codesign $*" >> "$MOCK_LOG"
if [ "${MOCK_CODESIGN_FAIL:-0}" = 1 ]; then
    case " $* " in *" --sign "*) exit 41 ;; esac
fi
if [ "${MOCK_CODESIGN_VERIFY_FAIL:-0}" = 1 ]; then
    case " $* " in *" --verify "*) exit 47 ;; esac
fi
exit 0
''')
        self._mock("launchctl", r'''
echo "launchctl $*" >> "$MOCK_LOG"
# launchd 注册状态独立于进程存活：bootstrap 成功后应用可以立即退出。
job="$MOCK_STATE.job"
if [ ! -f "$job" ]; then echo "${MOCK_AGENT_ACTIVE:-0}" > "$job"; fi
case "$1" in
    print)
        [ "$(cat "$job")" = 1 ] || exit 1
        program="${MOCK_LOADED_BINARY:-$MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE}"
        if [ -f "$MOCK_UNHEALTHY_MARKER" ]; then program="${MOCK_ROLLBACK_BINARY:-$program}"; fi
        printf "\tprogram = %s\n" "$program"
        ;;
    bootout)
        if [ "${MOCK_BOOTOUT_FAIL:-0}" = 1 ]; then exit 42; fi
        echo 0 > "$job"
        if [ "${MOCK_KILL_INEFFECTIVE:-0}" != 1 ] && [ "${MOCK_EXIT_AFTER_PS_CHECKS:-0}" = 0 ]; then
            rm -f "$MOCK_STATE"
        fi
        ;;
    bootstrap)
        if [ "${MOCK_BOOTSTRAP_FAIL:-0}" = 1 ] || [ "$(cat "$job")" = 1 ]; then exit 49; fi
        echo 1 > "$job"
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
if [ -e "$MOCK_STATE" ]; then
    echo "99999 $MOCK_TARGET/Contents/MacOS/$MOCK_EXECUTABLE"
    if [ -n "${MOCK_EXIT_COUNTER:-}" ] && [ -f "$MOCK_EXIT_COUNTER" ]; then
        rem="$(cat "$MOCK_EXIT_COUNTER")"
        rem=$((rem - 1))
        if [ "$rem" -le 0 ]; then
            rm -f "$MOCK_STATE" "$MOCK_EXIT_COUNTER"
        else
            printf '%s\n' "$rem" > "$MOCK_EXIT_COUNTER"
        fi
    fi
fi
if [ "${MOCK_OTHER_COPY:-0}" = 1 ]; then echo "99998 /other/${MOCK_APP_NAME}/Contents/MacOS/$MOCK_EXECUTABLE"; fi
''')
        self._mock("pgrep", '[ -e "$MOCK_STATE" ]\n')
        self._mock("pkill", 'echo "pkill $*" >> "$MOCK_LOG"\nrm -f "$MOCK_STATE"\n')
        self._mock("sleep", 'if [ "${MOCK_LOG_SLEEP:-0}" = 1 ]; then echo "sleep $*" >> "$MOCK_LOG"; fi\nexit 0\n')
        self._mock("cp", r'''
echo "cp $*" >> "$MOCK_LOG"
if [ "${MOCK_CP_FAIL:-0}" = 1 ]; then
    case "$*" in *"/new/"*) exit 43 ;; esac
fi
if [ "${MOCK_APP_CHANGED:-0}" = 1 ]; then
    case "$*" in *"/new/"*)
        /usr/libexec/PlistBuddy -c 'Set :CUBuildVersion v3.0.0' "$MOCK_TARGET/Contents/Info.plist" ;;
    esac
fi
if [ "${MOCK_STAGE_CHANGED:-0}" = 1 ] && [[ "$3" == *"/new/"* ]]; then
    "$REAL_CP" "$@" || exit 43
    exec /usr/libexec/PlistBuddy -c 'Set :CUBuildVersion v3.0.0' "$3/Contents/Info.plist"
fi
if [ "${MOCK_RESTORE_FAIL:-0}" = 1 ]; then
    case "$*" in *"/old/"*) exit 43 ;; esac
fi
exec "$REAL_CP" "$@"
''')
        self._mock("mv", r'''
echo "mv $*" >> "$MOCK_LOG"
if [ "${MOCK_MV_SWAP_FAIL:-0}" = 1 ]; then
    case "$1" in *"/new/"*) exit 44 ;; esac
fi
if [ "${MOCK_RESTORE_FAIL:-0}" = 1 ]; then
    case "$1" in *"/old/"*) exit 44 ;; esac
fi
exec "$REAL_MV" "$@"
''')
        self._mock("git", r'''
echo "git $*" >> "$MOCK_LOG"
if [ "$1" = "-C" ]; then shift 2; fi
case "$1" in
    status|ls-files)
        if [ "${MOCK_REAL_INPUTS:-0}" = 1 ]; then exec /usr/bin/git "$@"; fi
        if [ "${MOCK_CHANGED_AFTER_BUILD:-0}" = 1 ] && grep -qx build "$MOCK_LOG"; then
            echo " M KimiUsage.swift"
        fi
        if [ "$1" = status ]; then printf %s "${MOCK_DIRTY:-}"; fi
        exit 0 ;;
    diff|fetch|tag|update-ref) exit 0 ;;
    push) exit "${MOCK_GIT_PUSH_FAIL:-0}" ;;
    remote)
        if [[ "$*" == *--push* && -n "${MOCK_PUSH_URL:-}" ]]; then
            printf '%s\n' "$MOCK_PUSH_URL"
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
        # build.sh 的 macOS 26+ SDK 校验入口：默认模拟新 SDK，可用 MOCK_SDK_VERSION 覆盖（空串模拟无版本输出）
        self._mock("xcrun", r'''
if [ "$1" = "--show-sdk-version" ]; then
    echo "${MOCK_SDK_VERSION-27.2}"
    exit 0
fi
exec /usr/bin/xcrun "$@"
''')

    def make_app(self, parent, version, marker):
        app = parent / APP_NAME
        binary = app / "Contents" / "MacOS" / EXECUTABLE
        resources = app / "Contents" / "Resources"
        binary.parent.mkdir(parents=True)
        resources.mkdir(parents=True)
        info = {
            "CFBundleIdentifier": LABEL,
            "CFBundleExecutable": EXECUTABLE,
            "CFBundleShortVersionString": version.lstrip("v"),
            "CFBundleVersion": version.lstrip("v"),
            "CUBuildVersion": version,
        }
        with (app / "Contents" / "Info.plist").open("wb") as handle:
            plistlib.dump(info, handle)
        binary.write_text(r'''#!/bin/bash
case "${1:-}" in
    --self-test)
        echo "self-test" >> "$MOCK_LOG"
        [ "${MOCK_SELF_TEST_FAIL:-0}" = 1 ] && exit 51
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
            plistlib.dump({"ProgramArguments": [str(installed / "Contents" / "MacOS" / EXECUTABLE)]}, handle)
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

    def test_no_complete_release_preserves_old_app_and_service(self):
        installed = self.prepare_update()
        releases = [{"tag_name": "v3.0.0", "draft": False, "prerelease": False, "assets": []}]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(releases))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("没有找到 ZIP 和 SHA256 齐全", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_sha256_mismatch_aborts_before_any_replacement(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_SHA256_BAD="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("SHA256", result.stdout)
        self.assertFalse(any("bootout" in line for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

    def test_wrong_bundle_identifier_aborts_before_self_test(self):
        installed = self.prepare_update()
        plist = Path(self.env["MOCK_PAYLOAD"]) / "Contents" / "Info.plist"
        info = plistlib.loads(plist.read_bytes())
        info["CFBundleIdentifier"] = "com.example.unrelated"
        plist.write_bytes(plistlib.dumps(info))
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("self-test", self.log_lines())
        self.assertEqual(self.marker(installed), "old")

    def test_checksum_for_other_file_does_not_verify_zip(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CHECKSUM_WRONG_FILE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("SHA256", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("unzip ") for line in self.log_lines()))

    def test_renamed_bundle_cannot_redirect_update_to_neighbor(self):
        installed = self.prepare_update()
        other = installed.with_name("KimiUsage copy.app")
        shutil.copytree(installed, other)
        result = self.run_update(other)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("curl ") for line in self.log_lines()))

    def test_changed_install_during_staging_aborts_before_stop(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_APP_CHANGED="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any("bootout" in line or line.startswith("kill ") for line in self.log_lines()))

    def test_changed_staged_version_aborts_before_stop(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_STAGE_CHANGED="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("暂存", result.stdout)
        self.assertFalse(any("bootout" in line or line.startswith("kill ") for line in self.log_lines()))
        self.assertTrue(self.state.exists())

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

    def test_bootstrap_failure_falls_back_to_direct_launch(self):
        # LaunchAgent 加载失败但新版本本身健康时，降级 open -n 直启而不是回滚更新
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTSTRAP_FAIL="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertIn("LaunchAgent 加载失败", result.stdout)
        self.assertTrue(any(line.startswith("open -n") for line in self.log_lines()))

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

    def test_rollback_unloads_new_job_even_if_not_loaded_before_update(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_AGENT_ACTIVE="0", MOCK_UNHEALTHY_ONCE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("启动后未稳定驻留", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())
        actions = [line.split()[1] for line in self.log_lines()
                   if line.startswith(("launchctl bootstrap ", "launchctl bootout "))]
        self.assertEqual(actions, ["bootstrap", "bootout", "bootstrap"])
        self.assertFalse(any(line.startswith("open -n") for line in self.log_lines()))

    def test_rollback_leaves_job_that_now_points_to_another_copy(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_UNHEALTHY_ONCE="1", MOCK_ROLLBACK_BINARY="/other/KimiUsage")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        # 只允许卸载更新前核实过的旧服务，不可在回滚时卸载路径已变化的服务。
        self.assertEqual(sum(line.startswith("launchctl bootout ") for line in self.log_lines()), 1)

    def test_bootout_failure_does_not_replace_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_BOOTOUT_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("mv ") for line in self.log_lines()))

    def test_swap_step_protocol_is_locked_between_script_and_app(self):
        # Swift 侧用 grep 文案（'4/5'/'5/5'）判定更新失败弹窗与 installing 阶段，
        # 脚本措辞一旦改动协议即静默断裂；此测试双向锁定。
        updater = UPDATE.read_text()
        self.assertIn('echo "==> 4/5', updater)
        self.assertIn('echo "==> 5/5', updater)
        source = (ROOT / f"{EXECUTABLE}.swift").read_text()
        self.assertIn("grep -q '4/5'", source)
        self.assertIn('log.contains("4/5")', source)
        self.assertIn('log.contains("5/5")', source)

    def test_interrupted_swap_self_heals_then_updates(self):
        installed = self.prepare_update()
        work = self.apps / f".{APP_NAME}.update.crashtest"
        old = work / "old" / APP_NAME
        old.parent.mkdir(parents=True)
        shutil.move(str(installed), str(old))
        marker = self.apps / f".{APP_NAME}.update-pending"
        marker.write_text(f"{work}\n")
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertFalse(marker.exists())
        self.assertFalse(work.exists())

    def test_restore_failure_preserves_marker_and_allows_retry(self):
        installed = self.prepare_update()
        work = self.apps / f".{APP_NAME}.update.retry01"
        old = work / "old" / APP_NAME
        old.parent.mkdir(parents=True)
        shutil.move(str(installed), str(old))
        marker = self.apps / f".{APP_NAME}.update-pending"
        marker.write_text(f"{work}\n")
        result = self.run_update(MOCK_RESTORE_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(old), "old")
        self.assertTrue(marker.exists())
        self.assertEqual(marker.read_text(), f"{work}\n")
        self.assertEqual(self.run_update().returncode, 0)
        self.assertEqual(self.marker(installed), "new")
        self.assertFalse(marker.exists())

    def test_recovery_refuses_work_outside_install_directory(self):
        installed = self.prepare_update()
        work = self.base / f".{APP_NAME}.update.other1"
        old = work / "old" / APP_NAME
        old.parent.mkdir(parents=True)
        shutil.move(str(installed), str(old))
        marker = self.apps / f".{APP_NAME}.update-pending"
        marker.write_text(f"{work}\n")
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertTrue(old.is_dir() and marker.exists())
        self.assertFalse(installed.exists())
        self.assertFalse(any(line.startswith("curl ") for line in self.log_lines()))

    def test_pending_marker_without_crash_is_cleaned_up(self):
        installed = self.prepare_update()
        marker = self.apps / f".{APP_NAME}.update-pending"
        marker.write_text(f"{self.apps}/nonexistent-work\n")
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertFalse(marker.exists())

    def test_releases_json_download_failure_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_FAIL_URL_SUBSTR="api.github.com")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("Release 信息获取失败", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())

    def test_zip_download_failure_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_FAIL_URL_SUBSTR=f"download/v2.0.0/{EXECUTABLE}.zip")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("发布包下载失败", result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(self.state.exists())

    def test_sha256_download_failure_preserves_old_app(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_CURL_FAIL_URL_SUBSTR=f"{EXECUTABLE}.zip.sha256")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("校验文件下载失败", result.stdout)
        self.assertEqual(self.marker(installed), "old")

    def test_unexpected_zip_url_is_rejected(self):
        installed = self.prepare_update()
        evil = [{
            "tag_name": "v2.0.0", "draft": False, "prerelease": False,
            "assets": [
                {"name": f"{EXECUTABLE}.zip", "browser_download_url": f"https://evil.example.com/{EXECUTABLE}.zip"},
                {"name": f"{EXECUTABLE}.zip.sha256",
                 "browser_download_url": f"https://github.com/{REPO}/releases/download/v2.0.0/{EXECUTABLE}.zip.sha256"},
            ],
        }]
        result = self.run_update(MOCK_RELEASES_JSON=json.dumps(evil))
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("非预期的 ZIP 地址", result.stdout)
        self.assertEqual(self.marker(installed), "old")

    def test_old_process_stuck_aborts_before_swap(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_KILL_INEFFECTIVE="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("旧进程仍未退出", result.stdout)
        self.assertFalse(any(line.startswith(("open ", "launchctl bootstrap")) for line in self.log_lines()))
        self.assertEqual(self.marker(installed), "old")
        self.assertTrue(installed.exists())

    def test_stop_target_polling_succeeds_after_delayed_exit(self):
        installed = self.prepare_update()
        counter = self.base / "exit.counter"
        result = self.run_update(
            MOCK_EXIT_AFTER_PS_CHECKS="2",
            MOCK_EXIT_COUNTER=str(counter),
            MOCK_LOG_SLEEP="1",
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertTrue(self.state.exists())
        poll_sleeps = [line for line in self.log_lines() if line == "sleep 0.2"]
        self.assertEqual(poll_sleeps, ["sleep 0.2", "sleep 0.2"])

    def test_unparseable_current_version_reports_instead_of_misleading(self):
        installed = self.prepare_update()
        info_path = installed / "Contents" / "Info.plist"
        with info_path.open("rb") as f:
            info = plistlib.load(f)
        info["CUBuildVersion"] = "unknown"
        with info_path.open("wb") as f:
            plistlib.dump(info, f)
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("版本号不可比较", result.stdout)
        self.assertNotIn("目标版本必须高于当前应用", result.stdout)
        self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))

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
        for blocked_version in ("v2.0.0", "v3.0.0"):
            self.log.write_text("")
            info["CUBuildVersion"] = blocked_version
            with info_path.open("wb") as f: plistlib.dump(info, f)
            result = self.run_update()
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn("目标版本必须高于当前应用", result.stdout)
            self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
            self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))
        self.log.write_text("")
        info["CUBuildVersion"] = "v1.0.0"
        with info_path.open("wb") as f: plistlib.dump(info, f)
        result = self.run_update(MOCK_OTHER_COPY="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_loaded_agent_mismatch_rejected_even_when_plist_matches(self):
        installed = self.prepare_update()
        result = self.run_update(MOCK_LOADED_BINARY="/other/KimiUsage")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "old")
        self.assertIn("已加载的 LaunchAgent", result.stdout)
        self.assertFalse(any(line.startswith("curl") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("mktemp") for line in self.log_lines()))
        self.assertFalse(any("bootout" in line for line in self.log_lines()))

    def test_loaded_job_without_plist_updates_without_bootstrap(self):
        # LaunchAgent 偏好（plist）与加载态（job）解耦：job 已加载但 plist 缺失不再永久阻断更新；
        # 停旧按加载态 bootout，启动按偏好（缺失 = OFF）open -n 直启，更新后不 bootstrap
        installed = self.prepare_update()
        (self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist").unlink()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertFalse(any("bootstrap" in line for line in launch_lines))
        self.assertTrue(self.state.exists())

    def test_matching_plist_bootstraps_after_update_and_is_preserved(self):
        # plist 存在且指向本副本 = 偏好 ON：停旧 bootout，更新完成后 bootstrap 恢复保活，
        # 且 plist 本身原样保留（更新脚本从不增删用户偏好文件）
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        self.assertTrue(plist.exists())
        with plist.open("rb") as f:
            self.assertEqual(plistlib.load(f)["ProgramArguments"],
                             [str(installed / "Contents" / "MacOS" / EXECUTABLE)])

    def test_plist_pointing_elsewhere_neither_aborts_nor_bootstraps(self):
        # plist 指向另一副本 = 偏好 OFF：不中止（加载态校验与旧版一致仍在）、不 bootstrap、
        # 不动别人的 plist；job 的 program 仍是本副本时按加载态照常 bootout
        installed = self.prepare_update()
        plist = self.home / "Library" / "LaunchAgents" / f"{LABEL}.plist"
        with plist.open("wb") as f:
            plistlib.dump({"ProgramArguments": ["/other/KimiUsage"]}, f)
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        self.assertNotIn("指向另一副本", result.stdout)
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertTrue(any("bootout" in line for line in launch_lines))
        self.assertFalse(any("bootstrap" in line for line in launch_lines))
        self.assertTrue(plist.exists())
        with plist.open("rb") as f:
            self.assertEqual(plistlib.load(f)["ProgramArguments"], ["/other/KimiUsage"])

    def test_unloaded_job_with_matching_plist_bootstraps(self):
        # Q2 象限（偏好 ON + job 未加载）：停旧无 bootout（幂等，无 job 可退），启动按
        # 偏好 bootstrap 保活。旧代码 job 未加载时从不读 plist、走 open -n 直启丢保活，
        # 此用例锁定该缺陷已修复（防回归）。
        installed = self.prepare_update()
        result = self.run_update(MOCK_AGENT_ACTIVE="0")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.marker(installed), "new")
        launch_lines = [line for line in self.log_lines() if line.startswith("launchctl")]
        self.assertFalse(any("bootout" in line for line in launch_lines))
        self.assertTrue(any("bootstrap" in line for line in launch_lines))
        self.assertTrue(self.state.exists())

    def prepare_release(self):
        project = self.base / "release-project"
        (project / "scripts").mkdir(parents=True)
        (project / "release-notes").mkdir()
        (project / "release-notes" / "v9.9.9.md").write_text("版本说明\n")
        shutil.copy2(RELEASE, project / "scripts" / "release.sh")
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        template = self.make_app(self.base / "release-template", "v9.9.9", "release")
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
        self.assertLess(lines.index("self-test"), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("codesign --verify")), push)
        self.assertLess(next(i for i, line in enumerate(lines) if line.startswith("unzip -t")), push)
        gh_line = next(line for line in lines if line.startswith("gh release create"))
        self.assertIn(f"{EXECUTABLE}.zip.sha256", gh_line)
        self.assertIn("--notes-file", gh_line)

    def test_missing_or_empty_notes_block_release_before_tag(self):
        project = self.prepare_release()
        notes = project / "release-notes" / "v9.9.9.md"
        for value in (None, "  \n"):
            if value is None:
                notes.unlink(missing_ok=True)
            else:
                notes.write_text(value)
            result = self.run_release(project)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertFalse(any(line.startswith("git tag") or line.startswith("git push") for line in self.log_lines()))

    def test_existing_release_with_different_notes_blocks_push(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_RELEASE_EXISTS="1", MOCK_RELEASE_BODY="不同的说明")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("不一致", result.stdout)
        self.assertFalse(any(line.startswith("git push") or line.startswith("gh release upload") for line in self.log_lines()))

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

    def test_self_test_failure_blocks_push_release_and_cleans_local_tag(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_SELF_TEST_FAIL="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        lines = self.log_lines()
        self.assertFalse(any(line.startswith("git push") for line in lines))
        self.assertFalse(any(line.startswith("gh release create") for line in lines))
        self.assertTrue(any("update-ref -d refs/tags/v9.9.9 deadbeef" in line for line in lines), lines)

    def test_wrong_origin_is_rejected_before_tagging(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_ORIGIN_REPO="someone/other-repository")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_release_rejects_divergent_or_multiple_push_urls_without_echoing_them(self):
        project = self.prepare_release()
        other = "https://fixture-secret@github.com/someone/other-repository.git"
        for value in [other, f"git@github.com:{REPO}.git\n{other}"]:
            result = self.run_release(project, MOCK_PUSH_URL=value)
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertNotIn("fixture-secret", result.stdout)
            self.assertFalse(any(line.startswith(("git fetch", "git tag", "git push", "build"))
                                 for line in self.log_lines()))

    def test_release_input_change_while_building_blocks_push(self):
        project = self.prepare_release()
        result = self.run_release(project, MOCK_CHANGED_AFTER_BUILD="1")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("build", self.log_lines())
        self.assertFalse(any(line.startswith(("git push", "gh release create", "gh release upload"))
                             for line in self.log_lines()))

    def test_wrong_updater_label_is_rejected_before_tagging(self):
        project = self.prepare_release()
        updater = project / "scripts" / "update.sh"
        updater.write_text(updater.read_text().replace(f'LABEL="{LABEL}"', 'LABEL="com.local.wrong"'))
        result = self.run_release(project)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertFalse(any(line.startswith("git tag") for line in self.log_lines()))
        self.assertFalse(any(line.startswith("git push") for line in self.log_lines()))

    def test_menu_bar_appearance_reconcile_never_hides_status_item(self):
        source = (ROOT / f"{EXECUTABLE}.swift").read_text()
        self.assertNotIn("lastBarNudge", source)
        self.assertNotIn("statusItem.isVisible = false", source)
        self.assertIn("statusItem.button?.observe(\\.effectiveAppearance)", source)
        self.assertIn("self?.reconcileBarAppearance()", source)
        self.assertIn("img.cacheMode = .never", source)

    def test_update_process_preserves_user_file_permissions(self):
        source = (ROOT / f"{EXECUTABLE}.swift").read_text()
        controller = source.split("final class UpdateProgressController", 1)[1].split("// MARK: - 版本与更新检查", 1)[0]
        self.assertNotIn('"submit"', controller)
        self.assertNotIn("launchctl remove", controller)
        self.assertNotIn("waitUntilExit()", controller)
        self.assertIn('launch.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")', controller)
        self.assertIn('launch.arguments = ["/bin/bash", wrapper.path, dir.path, targetTag, appPath]', controller)
        self.assertIn('launch.currentDirectoryURL = dir', controller)
        self.assertIn('launch.standardInput = FileHandle.nullDevice', controller)
        self.assertIn('launch.standardOutput = FileHandle.nullDevice; launch.standardError = FileHandle.nullDevice', controller)
        self.assertIn('try launch.run()', controller)
        self.assertIn('attributes: [.posixPermissions: 0o700]', controller)
        self.assertNotRegex(controller, r'(?m)^\s*(?:umask|chmod|chown)\b')

        # Execute the actual generated wrapper with a harmless fake updater.
        # A nonzero exit keeps the temporary artifacts available for inspection.
        match = re.search(r'let wrapperText = """\n(.*?)\n\s*"""', controller, re.DOTALL)
        self.assertIsNotNone(match)
        work = self.base / "update work"
        work.mkdir(mode=0o700)
        wrapper = work / "run.sh"
        wrapper.write_text(textwrap.dedent(match.group(1)) + "\n")
        (work / "update.sh").write_text(
            '#!/bin/bash\nkill -HUP "$$"\nprintf "%s\\n%s\\n" "$1" "$2" > "$UPDATE_PROGRESS_FILE"\n'
            'touch user-created-file\nexit 17\n'
        )
        result = subprocess.run(
            ["/usr/bin/nohup", "/bin/bash", str(wrapper), str(work), "v2.0.0", "/tmp/app with spaces"],
            cwd=work, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            umask=0o027, timeout=10, check=False,
        )
        self.assertEqual(result.returncode, 17)
        self.assertEqual((work / "result").read_text(), "17")
        self.assertEqual((work / "progress").read_text().splitlines(), ["v2.0.0", "/tmp/app with spaces"])
        self.assertEqual((work / "user-created-file").stat().st_mode & 0o777, 0o640)

    def test_update_failure_dialog_fallback_starts_at_swap(self):
        source = (ROOT / f"{EXECUTABLE}.swift").read_text()
        match = re.search(r'let wrapperText = """\n(.*?)\n\s*"""', source, re.DOTALL)
        self.assertIsNotNone(match)
        wrapper_text = textwrap.dedent(match.group(1))
        # Run the real failure path with no installer, macOS dialog or network.
        self.assertEqual(wrapper_text.count("/usr/bin/osascript"), 1)
        wrapper_text = wrapper_text.replace("/usr/bin/osascript", '/bin/bash "$1/fake-alert"')
        for name, step, count in [
            ("before swap", "3/5", 0),
            ("swap started", "4/5", 1),
        ]:
            with self.subTest(name=name):
                work = self.base / name
                work.mkdir(mode=0o700)
                wrapper = work / "run.sh"
                wrapper.write_text(wrapper_text + "\n")
                (work / "update.sh").write_text(f'echo "==> {step} fixture"\necho "!! test failure"\nexit 17\n')
                (work / "fake-alert").write_text('echo "$2" >> alerts\n')
                result = subprocess.run(
                    ["/bin/bash", str(wrapper), str(work), "v9.9.9", "/tmp/mock.app"],
                    cwd=work, capture_output=True, timeout=10, check=False,
                )
                self.assertEqual(result.returncode, 17)
                self.assertEqual((work / "result").read_text(), "17")
                alerts = work / "alerts"
                self.assertEqual(alerts.read_text().splitlines() if alerts.exists() else [], ["!! test failure"] * count)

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

    def _prepare_build_project(self):
        project = self.base / "build-project"
        (project / "scripts").mkdir(parents=True)
        shutil.copy2(BUILD, project / "build.sh")
        shutil.copy2(ROOT / "Info.plist", project / "Info.plist")
        shutil.copy2(ROOT / "AppIcon.icns", project / "AppIcon.icns")
        shutil.copy2(UPDATE, project / "scripts" / "update.sh")
        (project / f"{EXECUTABLE}.swift").write_text("// swiftc is mocked\n")
        return project

    def test_build_rejects_sdk_older_than_macos26(self):
        project = self._prepare_build_project()
        for sdk in ("15.4", "abc", ""):
            self.log.write_text("")
            result = subprocess.run(
                ["bash", str(project / "build.sh")], cwd=project,
                env={**self.env, "MOCK_SDK_VERSION": sdk}, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
            )
            self.assertNotEqual(result.returncode, 0, f"sdk={sdk!r}: {result.stdout}")
            self.assertNotIn("== 编译", result.stdout)
            self.assertNotIn("== 完成:", result.stdout)
            self.assertIn("macOS 26+ SDK", result.stdout)
            self.assertFalse([line for line in self.log_lines() if line.startswith("swiftc ")],
                             f"swiftc ran despite sdk={sdk!r}")

    def test_build_keeps_macos13_target_and_passes_sdk_check(self):
        project = self._prepare_build_project()
        for sdk in ("26.0", "27.2"):
            self.log.write_text("")
            result = subprocess.run(
                ["bash", str(project / "build.sh")], cwd=project,
                env={**self.env, "MOCK_SDK_VERSION": sdk}, text=True,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
            )
            self.assertEqual(result.returncode, 0, f"sdk={sdk}: {result.stdout}")
            self.assertIn("== 完成:", result.stdout)
        swift_calls = [line for line in self.log_lines() if line.startswith("swiftc ")]
        self.assertTrue(swift_calls, "swiftc was never invoked")
        for line in swift_calls:
            self.assertIn("-target arm64-apple-macos13.0", line)


if __name__ == "__main__":
    unittest.main()
