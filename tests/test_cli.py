import types
import unittest
from pathlib import Path
from unittest import mock

from tools.iac import cli
from tools.iac import deploy as contract
from tools.iac import lifecycle
from tools.iac.inventory import Inventory

ROOT = Path(__file__).resolve().parents[1]
INVENTORY = Inventory.load(ROOT)
OBSERVED = lifecycle.Observed(current="c" * 12, configs=())
CONTAINER_OBSERVED = lifecycle.ContainerObserved(id="id-1", started_at="t", image_id="sha256:" + "a" * 64)


def observing():
    return (
        mock.patch.object(cli.lifecycle, "observe", return_value=OBSERVED),
        mock.patch.object(cli.lifecycle, "observe_container", return_value=CONTAINER_OBSERVED),
    )


def namespace(**overrides):
    base = {
        "deployment": None,
        "artifact": "artifact.json",
        "workload": "tansu",
        "environment": "disposable",
        "archive": "release.tar.gz",
        "release": None,
        "allow_production": False,
        "check": False,
        "recovery": False,
        "token": None,
        "app_root": None,
        "recovery_command": None,
        "state": None,
        "json": True,
    }
    base.update(overrides)
    return types.SimpleNamespace(**base)


def desired(disposable=True):
    target = contract.Target("tansu", "disposable", "lisa", disposable)
    return contract.Desired(
        target=target,
        root="/opt/tansu",
        services=("tansu",),
        config=(),
        probe=contract.Probe(command="probe", expect="ok", timeout=5),
        retain=2,
    )


def container_workload(disposable=True):
    target = contract.Target("discover", "iac-preview", "lisa", disposable)
    return contract.ContainerDesired(
        target=target,
        mode="iac-preview",
        container="discover-iac-preview-workerd",
        port=18466,
        health_host="hq-iac-preview.17166969.xyz",
        install_root="/home/josh/.work/discover-iac-preview",
        staging_root="/home/josh/.cache/discover-iac-preview",
        activator=("node", "{stage}/activate.mjs", "{mode}", "{release}", "{stage}"),
        mounts=("/app", "/state"),
        probe=contract.Probe(command="probe", expect="ok", timeout=5, release_field="release"),
    )


def receipt(result, errors=()):
    return lifecycle.Receipt(
        target="tansu:disposable@lisa",
        run="20261212T000000000000Z-00000000",
        release="d" * 12,
        result=result,
        previous=None,
        restarted=(),
        marker=None,
        errors=tuple(errors),
    )


class CanonicalDeployTest(unittest.TestCase):
    def run_deploy(self, arguments, workload=None, descriptor=None, outcome=None):
        native_observe, container_observe = observing()
        with (
            native_observe,
            container_observe,
            mock.patch.object(cli, "load_workload", return_value=workload) as load,
            mock.patch.object(cli, "load_descriptor", return_value=descriptor) as describe,
            mock.patch.object(cli.lifecycle, "deploy", return_value=outcome) as run,
        ):
            code = cli._deploy(INVENTORY, ROOT, arguments)
        return code, load, describe, run

    def test_deploy_success(self):
        code, _, _, run = self.run_deploy(
            namespace(), workload=desired(), descriptor=object(), outcome=receipt("deployed")
        )
        self.assertEqual(code, 0)
        plan = run.call_args.args[2]
        self.assertEqual(plan.target.label, "tansu:disposable@lisa")
        self.assertEqual(plan.root, "/opt/tansu")
        self.assertEqual(plan.observed, OBSERVED)
        self.assertRegex(plan.run, lifecycle.RUN)
        self.assertRegex(plan.run, r"^\d{8}T\d{12}Z-[0-9a-f]{8}$")

    def test_deploy_missing_workload_is_usage(self):
        with mock.patch.object(cli, "load_workload") as load:
            code = cli._deploy(INVENTORY, ROOT, namespace(workload=None))
        self.assertEqual(code, 2)
        load.assert_not_called()

    def test_production_without_confirmation_is_usage(self):
        with mock.patch.object(cli, "load_workload", return_value=desired(False)) as load:
            with mock.patch.object(cli.lifecycle, "deploy") as run:
                code = cli._deploy(INVENTORY, ROOT, namespace())
        self.assertEqual(code, 2)
        load.assert_called_once()
        run.assert_not_called()

    def test_production_with_confirmation_proceeds(self):
        code, _, _, run = self.run_deploy(
            namespace(allow_production=True),
            workload=desired(False),
            descriptor=object(),
            outcome=receipt("deployed"),
        )
        self.assertEqual(code, 0)
        run.assert_called_once()

    def test_bad_descriptor_fails(self):
        with (
            mock.patch.object(cli, "load_workload", return_value=desired()),
            mock.patch.object(
                cli, "load_descriptor", side_effect=contract.DeployError("a", "b", "bad")
            ),
            mock.patch.object(cli.lifecycle, "deploy") as run,
        ):
            code = cli._deploy(INVENTORY, ROOT, namespace())
        self.assertEqual(code, 1)
        run.assert_not_called()

    def test_failed_receipt_fails(self):
        code, _, _, _ = self.run_deploy(
            namespace(), workload=desired(), descriptor=object(), outcome=receipt("failed", ("boom",))
        )
        self.assertEqual(code, 1)

    def test_legacy_flags_do_not_mix(self):
        code = cli._deploy(
            INVENTORY, ROOT, namespace(deployment="discover/iac-preview")
        )
        self.assertEqual(code, 2)

    def test_container_deploy_uses_the_container_backend(self):
        native_observe, container_observe = observing()
        with (
            native_observe,
            container_observe,
            mock.patch.object(cli, "load_workload", return_value=container_workload()),
            mock.patch.object(cli, "load_descriptor", return_value=object()),
            mock.patch.object(cli.lifecycle, "deploy") as native,
            mock.patch.object(
                cli.lifecycle, "deploy_container", return_value=receipt("no-op")
            ) as container,
        ):
            code = cli._deploy(
                INVENTORY, ROOT, namespace(workload="discover", environment="iac-preview")
            )
        self.assertEqual(code, 0)
        native.assert_not_called()
        plan = container.call_args.args[2]
        self.assertEqual(plan.target.label, "discover:iac-preview@lisa")
        self.assertEqual(plan.container, "discover-iac-preview-workerd")
        self.assertEqual(plan.probe.release_field, "release")
        self.assertEqual(plan.observed, CONTAINER_OBSERVED)


class CanonicalRollbackTest(unittest.TestCase):
    def rollback(self, arguments, workload, backend, outcome):
        native_observe, container_observe = observing()
        with (
            native_observe,
            container_observe,
            mock.patch.object(cli, "load_workload", return_value=workload),
            mock.patch.object(cli.lifecycle, backend, return_value=outcome) as run,
        ):
            code = cli._canonical_rollback(INVENTORY, ROOT, arguments)
        return code, run

    def test_rollback_to_a_named_release(self):
        code, run = self.rollback(namespace(release="d" * 12), desired(), "rollback", receipt("rolled-back"))
        self.assertEqual(code, 0)
        self.assertEqual(run.call_args.kwargs["release"], "d" * 12)
        self.assertEqual(run.call_args.kwargs["observed"], OBSERVED)

    def test_rollback_without_a_release_lets_the_engine_choose(self):
        code, run = self.rollback(namespace(), desired(), "rollback", receipt("rolled-back"))
        self.assertEqual(code, 0)
        self.assertIsNone(run.call_args.kwargs["release"])

    def test_rollback_failed_receipt_fails(self):
        code, _ = self.rollback(namespace(release="d" * 12), desired(), "rollback", receipt("failed", ("gone",)))
        self.assertEqual(code, 1)

    def test_container_rollback_uses_the_container_backend(self):
        code, run = self.rollback(
            namespace(workload="discover", environment="iac-preview"),
            container_workload(),
            "rollback_container",
            receipt("rolled-back"),
        )
        self.assertEqual(code, 0)
        self.assertEqual(run.call_args.kwargs["observed"], CONTAINER_OBSERVED)


if __name__ == "__main__":
    unittest.main()
