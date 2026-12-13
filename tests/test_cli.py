import contextlib
import io
import json
import unittest
from pathlib import Path
from unittest import mock

from tools.iac import cli, lifecycle, operate
from tools.iac.transport import Transport

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT / ".work" / "test-cli-state"


class NoContact(Transport):
    """A CLI test must never reach a host."""

    def run(self, host, script, **options):
        raise AssertionError(f"a CLI test contacted {host.id}")

    def upload(self, host, source, destination, **options):
        raise AssertionError(f"a CLI test contacted {host.id}")

    def download(self, host, source, destination, **options):
        raise AssertionError(f"a CLI test contacted {host.id}")


def receipt(result, errors=()):
    return lifecycle.Receipt(
        target="tansu:production@lisa",
        run="20261212T000000000000Z-00000000",
        release="d" * 12,
        result=result,
        previous="c" * 12,
        restarted=("tansu",),
        marker="pending",
        errors=tuple(errors),
    )


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch.object(cli, "Transport", NoContact):
        try:
            code = cli.main(["--root", str(ROOT), "--state", str(STATE), *argv])
        except SystemExit as exit:
            code = exit.code
    return code, out.getvalue(), err.getvalue()


class OperateSurfaceTest(unittest.TestCase):
    def test_deploy_passes_target_artifact_and_confirmation(self):
        outcome = operate.Outcome(receipt("deployed"), ("record the selection",), operate.DEPLOYED)
        with mock.patch.object(cli.operate, "deploy", return_value=outcome) as deploy:
            code, out, err = run("deploy", "tansu", "--artifact", ".work/release", "--yes", "--json")
        self.assertEqual(code, 0)
        args, kwargs = deploy.call_args
        self.assertEqual(args[0], ROOT)
        self.assertEqual(args[2], "tansu")
        self.assertEqual(args[3], STATE)
        self.assertEqual(kwargs["artifact"], ROOT / ".work/release")
        self.assertTrue(kwargs["yes"])
        document = json.loads(out)
        self.assertEqual(document["result"], "deployed")
        self.assertEqual(document["notes"], ["record the selection"])
        self.assertIn("record the selection", err)

    def test_deploy_without_artifact_uses_the_selection(self):
        with mock.patch.object(cli.operate, "deploy", return_value=operate.Outcome(receipt("no-op"), (), operate.DEPLOYED)) as deploy:
            code, out, _ = run("deploy", "tansu", "--yes")
        self.assertEqual(code, 0)
        self.assertIsNone(deploy.call_args.kwargs["artifact"])
        self.assertIn("tansu:production@lisa: no-op release " + "d" * 12, out)

    def test_failed_receipt_exits_nonzero_with_its_errors(self):
        failed = operate.Outcome(receipt("rolled-back", ["probe failed"]), (), operate.DEPLOYED)
        with mock.patch.object(cli.operate, "deploy", return_value=failed):
            code, _, err = run("deploy", "tansu", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("probe failed", err)

    def test_a_reverted_deploy_exits_nonzero_through_the_operator_path(self):
        descriptor = mock.Mock(release="d" * 12, archive_sha256="a" * 64)
        with (
            mock.patch.object(operate, "_selected_artifact", return_value=descriptor),
            mock.patch.object(operate, "_archive_of", return_value=ROOT / "archive"),
            mock.patch.object(operate, "emitter", return_value=None),
            mock.patch.object(operate.lifecycle, "settle"),
            mock.patch.object(operate.lifecycle, "observe", return_value=lifecycle.Observed(current=None, configs=())),
            mock.patch.object(operate.lifecycle, "deploy", return_value=receipt("rolled-back", ["probe failed"])),
        ):
            code, out, err = run("deploy", "tansu", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("rolled-back", out)
        self.assertIn("probe failed", err)

    def test_a_reverted_rollback_exits_nonzero_through_the_operator_path(self):
        with (
            mock.patch.object(operate, "emitter", return_value=None),
            mock.patch.object(operate.lifecycle, "settle"),
            mock.patch.object(operate.lifecycle, "observe", return_value=lifecycle.Observed(current=None, configs=())),
            mock.patch.object(operate.lifecycle, "rollback", return_value=receipt("failed", ["readiness probe failed"])),
        ):
            code, out, err = run("rollback", "tansu", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("readiness probe failed", err)
        with (
            mock.patch.object(operate, "emitter", return_value=None),
            mock.patch.object(operate.lifecycle, "settle"),
            mock.patch.object(operate.lifecycle, "observe", return_value=lifecycle.Observed(current=None, configs=())),
            mock.patch.object(operate.lifecycle, "rollback", return_value=receipt("rolled-back")),
        ):
            code, _, _ = run("rollback", "tansu", "--yes")
        self.assertEqual(code, 0)

    def test_usage_errors_exit_two(self):
        error = operate.OperateError("tansu:production@lisa is a production target; pass --yes to confirm", usage=True)
        with mock.patch.object(cli.operate, "deploy", side_effect=error):
            code, _, err = run("deploy", "tansu")
        self.assertEqual(code, 2)
        self.assertIn("--yes", err)

    def test_engine_errors_exit_one(self):
        with mock.patch.object(cli.operate, "rollback", side_effect=lifecycle.LifecycleError("tansu:production@lisa", "held by another run")):
            code, _, err = run("rollback", "tansu", "--yes")
        self.assertEqual(code, 1)
        self.assertIn("held by another run", err)

    def test_interrupt_reports_how_to_settle(self):
        with (
            mock.patch.object(cli.operate, "deploy", side_effect=KeyboardInterrupt),
            mock.patch.object(cli, "_interrupted", side_effect=SystemExit(130)) as interrupted,
        ):
            code, _, _ = run("deploy", "tansu", "--yes")
        self.assertEqual(code, 130)
        self.assertIn("next deploy or rollback settles", interrupted.call_args.args[0])

    def test_backup_and_restore_route_to_operate(self):
        record = lifecycle.BackupRecord(target="tansu:production@lisa", run="run-1", digest="e" * 64, release="d" * 12, path=STATE / "b")
        with mock.patch.object(cli.operate, "backup", return_value=record) as backup:
            code, out, _ = run("backup", "tansu", "--yes")
        self.assertEqual(code, 0)
        self.assertTrue(backup.call_args.kwargs["yes"])
        self.assertIn("e" * 64, out)
        with mock.patch.object(cli.operate, "restore", return_value="d" * 12) as restore:
            code, out, _ = run("restore", "tansu", "e" * 64, "--yes")
        self.assertEqual(code, 0)
        self.assertEqual(restore.call_args.kwargs["digest"], "e" * 64)
        self.assertIn("restored backup", out)

    def test_restore_needs_a_backup_digest(self):
        for argv in (("restore", "tansu", "--yes"), ("restore", "tansu", "abc123", "--yes")):
            with mock.patch.object(cli.operate, "restore") as restore:
                code, _, err = run(*argv)
            self.assertEqual(code, 2, argv)
            self.assertIn("BACKUP", err)
            restore.assert_not_called()

    def test_rollback_passes_the_named_release(self):
        with mock.patch.object(cli.operate, "rollback", return_value=operate.Outcome(receipt("rolled-back"), (), operate.ROLLED_BACK)) as rollback:
            code, _, _ = run("rollback", "tansu", "589dbf20d3cb", "--yes")
        self.assertEqual(code, 0)
        self.assertEqual(rollback.call_args.kwargs["release"], "589dbf20d3cb")
        self.assertTrue(rollback.call_args.kwargs["yes"])

    def test_status_with_a_target_reports_the_workload(self):
        document = {"target": "tansu:production@lisa", "release": "d" * 12}
        with mock.patch.object(cli.operate, "status", return_value=document) as status:
            code, out, _ = run("status", "tansu", "--json")
        self.assertEqual(code, 0)
        self.assertEqual(status.call_args.args[2], "tansu")
        self.assertEqual(json.loads(out), document)

    def test_deploy_and_rollback_need_a_target(self):
        for command in ("deploy", "rollback", "backup", "restore"):
            code, _, err = run(command, "--yes")
            self.assertEqual(code, 2, command)
            self.assertIn("WORKLOAD", err)

    def test_misplaced_arguments_are_usage(self):
        for argv, message in (
            (("validate", "tansu"), "WORKLOAD is only valid"),
            (("deploy", "tansu", "abc"), "RELEASE is only valid"),
            (("status", "tansu", "--yes"), "--yes is only valid"),
            (("status", "tansu", "--artifact", "x"), "only valid with deploy"),
        ):
            code, _, err = run(*argv)
            self.assertEqual(code, 2, argv)
            self.assertIn(message, err, argv)


if __name__ == "__main__":
    unittest.main()
