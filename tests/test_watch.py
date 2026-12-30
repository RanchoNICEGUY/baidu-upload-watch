"""只使用合成信号与假读取器。运行时无需百度网盘、账户或辅助功能权限。"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WATCH = ROOT / "baidu_upload_watch.sh"
ADAPTER = ROOT / "lib/upload.applescript"
SHELL = "/bin/bash"
ENV = {"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"}
DONE = "连续观察到队列完成提示"
COMPLETE = ["complete"] * 3


def command(args, cwd, **env):
    return subprocess.run(
        args, cwd=cwd, env={**ENV, **env}, text=True, capture_output=True,
        stdin=subprocess.DEVNULL, timeout=10, check=False
    )


def offline(*args, status=0):
    # 真入口只允许离线路径。其他选项统一交给下方的模拟读取器。
    if not (args in [("--demo",), ("--help",)] or
            args[:1] == ("--simulate",) or args[:2] == ("--retry", "--simulate")):
        raise ValueError("只允许离线测试")
    with tempfile.TemporaryDirectory() as d:
        p = command([str(WATCH), *args], d)
        if list(Path(d).iterdir()):
            raise AssertionError("离线入口不应产生本地文件")
    if p.returncode != status:
        raise AssertionError((args, p.returncode, p.stdout, p.stderr))
    if p.stderr and status != 2:
        raise AssertionError("意外的标准错误输出")
    return p.stdout + p.stderr


class Replay(unittest.TestCase):
    def test_syntax(self):
        self.assertEqual(command([SHELL, "-n", str(WATCH)], ROOT).returncode, 0)

    def test_demo_and_help(self):
        self.assertIn("--simulate", offline("--help"))
        text = offline("--demo")
        self.assertIn("暂停", text)
        self.assertIn(DONE, text)

    def test_no_initial_success(self):
        self.assertNotIn(DONE, offline("--simulate", *COMPLETE, status=1))

    def test_confirmation_threshold(self):
        self.assertNotIn(DONE, offline("--simulate", "active", *COMPLETE[:2], status=1))
        self.assertIn(DONE, offline("--simulate", "active", *COMPLETE))

    def test_activity_interrupts_confirmation(self):
        text = offline("--simulate", "active", *COMPLETE[:2], "active", *COMPLETE[:2], status=1)
        self.assertNotIn(DONE, text)

    def test_unreliable_samples_forget_progress(self):
        for state in ("lost", "window", "ambiguous", "partial", "denied", "error",
                      "unknown", "paused", "retryable", "failed"):
            with self.subTest(state=state):
                text = offline("--simulate", "active", *COMPLETE[:2], state,
                               *COMPLETE, status=1)
                self.assertNotIn(DONE, text)
                self.assertNotIn("模拟重试", text)

    def test_recovery(self):
        text = offline("--simulate", "active", "lost", "window", "active", *COMPLETE)
        self.assertIn(DONE, text)

    def test_three_lost(self):
        text = offline("--simulate", "active", "partial", "denied", "unknown", status=3)
        self.assertNotIn(DONE, text)

    def test_default_read_only(self):
        text = offline("--simulate", *(["retryable"] * 10), status=1)
        self.assertNotIn("模拟重试", text)
        self.assertIn("只读", text)

    def test_retry_and_new_activity(self):
        text = offline("--retry", "--simulate", "retryable", "retryable", "active", *COMPLETE)
        self.assertEqual(text.count("模拟重试"), 1)
        self.assertIn(DONE, text)
        text = offline("--retry", "--simulate", "retryable", "retryable", *COMPLETE, status=1)
        self.assertNotIn(DONE, text)

    def test_retry_interruption(self):
        for gap in ("paused", "failed", "active", "lost", "unknown", "complete"):
            with self.subTest(gap=gap):
                text = offline("--retry", "--simulate", "retryable", gap,
                               "retryable", status=1)
                self.assertNotIn("模拟重试", text)

    def test_hard_limit(self):
        text = offline("--retry", "--simulate", *(["retryable"] * 10), status=4)
        self.assertEqual(text.count("模拟重试"), 3)

    def test_invalid_input_never_echoed(self):
        for argv in [("--simulate",), ("--simulate", "example-marker"),
                     ("--simulate", "active", *COMPLETE, "example-marker"),
                     ("--retry", "--simulate", "--dump")]:
            with self.subTest(argv=argv):
                self.assertNotIn("example-marker", offline(*argv, status=2))


class MockCollector(unittest.TestCase):
    """临时副本保留真实参数解析和分支；把原生命令替换成仅消费合成信号的程序。"""

    def mock(self, flags, events, expected):
        with tempfile.TemporaryDirectory(prefix="watch test ") as tmp:
            d = Path(tmp)
            (d / "lib").mkdir()
            (d / "lib/upload.applescript").write_text("-- inert fixture")
            source = WATCH.read_text()
            source = source.replace("/usr/bin/osascript", '"$STUB"')
            source = source.replace('/bin/sleep "$INTERVAL"', ":")
            source = source.replace("${OSTYPE:-}", "darwin")
            self.assertNotIn("/usr/bin/osascript", source)
            self.assertNotIn("/bin/sleep", source)
            (d / "watch.sh").write_text(source)
            (d / "signals").write_text("".join(s + "\n" for s in events))
            stub = d / "collector"
            stub.write_text("""#!/bin/bash
printf '%s\\n' "$2" >> calls
i=$(wc -l < calls)
reply=$(sed -n "${i}p" signals)
echo 'raw-test-stderr' >&2
case "$reply" in
  fail) exit 1 ;;
  '') exit 2 ;;
  *) printf '%s\\n' "$reply" ;;
esac
""")
            stub.chmod(0o700)
            p = command([SHELL, "./watch.sh", *flags], d, STUB=str(stub))
            self.assertEqual(p.returncode, expected, (p.stdout, p.stderr))
            self.assertNotIn("raw-test-", p.stderr + p.stdout)
            calls = (d / "calls").read_text().splitlines() if (d / "calls").exists() else []
            return calls, p.stdout

    def test_no_action_in_read_mode(self):
        for flags in ([], ["--debug"]):
            calls, text = self.mock(flags, ["retryable"] * 3 + ["active"] + COMPLETE, 0)
            self.assertEqual(calls, ["read"] * 7)
            self.assertIn(DONE, text)

    def test_offline_never_invokes_reader(self):
        for flags in (["--demo"], ["--retry", "--simulate", "retryable",
                                    "retryable", "active"] + COMPLETE):
            calls, text = self.mock(flags, [], 0)
            self.assertEqual(calls, [])
            self.assertIn(DONE, text)

    def test_once(self):
        calls, _ = self.mock(["--once"], ["active"], 1)
        self.assertEqual(calls, ["read"])
        calls, _ = self.mock(["--once"], ["raw-test-untrusted"], 3)
        self.assertEqual(calls, ["read"])

    def test_rejected_legacy_or_mixed_flags(self):
        for flags in (["--yes"], ["--dump"], ["--retry", "--debug"],
                      ["--once", "--retry"], ["--demo", "--retry"],
                      ["--retry", "--retry"], ["--retry", "--simulate"],
                      ["--raw-test-text"]):
            with self.subTest(flags=flags):
                calls, _ = self.mock(flags, [], 2)
                self.assertEqual(calls, [])

    def test_read_failures_not_completion(self):
        calls, text = self.mock([], ["active", "fail", "raw-test-data", "error"], 3)
        self.assertEqual(calls, ["read"] * 4)
        self.assertNotIn(DONE, text)

    def test_unknown_retry_result_stops_at_one(self):
        for signal in ("changed", "fail", "lost", "raw-test-content", "active"):
            with self.subTest(signal=signal):
                calls, text = self.mock(["--retry"], ["retryable", "retryable", signal], 5)
                self.assertEqual(calls, ["read", "read", "retry"])
                self.assertNotIn(DONE, text)

    def test_limited_retries_and_recovery(self):
        batch = ["retryable", "retryable", "requested"]
        calls, text = self.mock(["--retry"], batch * 3 + ["retryable"], 4)
        self.assertEqual(calls, ["read", "read", "retry"] * 3 + ["read"])
        calls, text = self.mock(["--retry"], batch + ["active"] + COMPLETE, 0)
        self.assertEqual(calls, ["read", "read", "retry"] + ["read"] * 4)
        self.assertIn(DONE, text)


@unittest.skipUnless(sys.platform == "darwin", "需要 macOS 的 AppleScript 工具")
class NativeSyntaxAndPureLogic(unittest.TestCase):
    def test_compile_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = command(["/usr/bin/osacompile", "-o", str(Path(tmp) / "syntax.scpt"),
                         str(ADAPTER)], tmp)
            self.assertEqual(p.returncode, 0, p.stderr)

    def test_classification_only(self):
        rows = [
            ("上传列表", ["全部完成"], [], "complete"),
            ("传输", ["全部完成"], [], "unknown"),
            ("上传列表", ["已完成"], [], "unknown"),
            ("传输列表", ["上传任务已全部完成"], [], "complete"),
            ("上传列表", ["正在上传 50%"], ["暂停上传"], "active"),
            ("传输", ["上传速度 3 MB/s"], [], "active"),
            ("上传列表", ["全部完成", "正在下载"], [], "unknown"),
            ("上传列表", ["全部完成", "正在上传"], [], "active"),
            ("上传列表", ["上传失败"], ["重新上传"], "retryable"),
            ("上传列表", ["上传失败"], ["重试"], "failed"),
            ("上传列表", ["上传失败"], ["全部重新上传"], "failed"),
            ("传输", ["上传失败"], ["重新上传", "重新上传"], "failed"),
            ("传输", ["上传失败", "上传失败"], ["重新上传"], "failed"),
            ("传输", ["上传失败", "正在上传"], ["重新上传"], "failed"),
            ("传输", ["上传失败", "全部上传完成"], ["重新上传"], "failed"),
            ("传输", ["上传失败"], ["继续上传"], "paused"),
            ("传输", ["上传失败", "已暂停"], ["重新上传"], "paused"),
            ("上传列表", ["上传失败", "排队中"], ["重新上传"], "paused"),
            ("上传列表", ["网络异常", "全部完成"], [], "failed"),
            ("上传列表", [], [], "unknown"),
        ]
        pure, separator, _ = ADAPTER.read_text().partition("-- 原生适配器。")
        self.assertTrue(separator)
        self.assertTrue(pure.rstrip().endswith("end classifyView"))
        for term in ("application", "perform action", "do shell", "run script", "tell "):
            self.assertNotIn(term, pure.lower())

        def text_list(labels):
            return "{" + ", ".join(json.dumps(s, ensure_ascii=False) for s in labels) + "}"

        examples = [f'classifyView("{name}", {text_list(labels)}, {text_list(buttons)})'
                    for name, labels, buttons, _ in rows]
        program = pure + "\nreturn {" + ", ".join(examples) + "}"
        p = subprocess.run(["/usr/bin/osascript", "-l", "AppleScript", "-"],
                           input=program, capture_output=True, text=True,
                           timeout=10, check=False, env=ENV)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip().split(", "), [row[-1] for row in rows])


if __name__ == "__main__":
    unittest.main()
