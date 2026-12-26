##! The repository's tasks. Run them with `sh bootstrap/buildlib-tasks tools/tasks.xsh run TASK`.

use task_runner

let root = process.script_path()?.resolve()?.parent().parent()

let catalog = task_runner.Catalog(
  steps: [
    task_runner.Step(name: "xsh-check", needs: [], resources: [], effects: [],
                     action: .Argv([".tools/bin/xsht", "check", "boxes.xsh", "image/image.xsh", "image/worker/opt/worker/worker.xsh", "image/pretend/metadata.xsh", "lib", "tests", "tools"])),
    task_runner.Step(name: "xsh-test", needs: ["xsh-check"], resources: [], effects: [.Write],
                     action: .Argv([".tools/bin/xsht", "test"])),
    task_runner.Step(name: "image-lock", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "lock", "host"])),
    task_runner.Step(name: "image-build", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "build", "host"])),
    task_runner.Step(name: "bundle", needs: [], resources: ["image"], effects: [.Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "bundle"])),
    task_runner.Step(name: "image-qualify", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "qualify", "host"])),
    task_runner.Step(name: "worker-lock", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "lock", "worker"])),
    task_runner.Step(name: "worker-build", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "build", "worker"])),
    task_runner.Step(name: "worker-qualify", needs: [], resources: ["image"], effects: [.Network, .Write],
                     action: .Argv([".tools/bin/xsh", "image/image.xsh", "--", "qualify", "worker"])),
  ],
  tasks: [
    task_runner.Task(name: "check", summary: "everything lint and test do", targets: ["xsh-test"]),
    task_runner.Task(name: "lint", summary: "type-check the XSH code", targets: ["xsh-check"]),
    task_runner.Task(name: "test", summary: "type-check and test the XSH code", targets: ["xsh-test"]),
    task_runner.Task(name: "image", summary: "build the control host image from its package lock", targets: ["image-build"]),
    task_runner.Task(name: "bundle", summary: "pack only boxes, for a host that already runs", targets: ["bundle"]),
    task_runner.Task(name: "image-lock", summary: "resolve the packages of the image again and rewrite the lock", targets: ["image-lock"]),
    task_runner.Task(name: "image-qualify", summary: "boot the newest image in QEMU and check it", targets: ["image-qualify"]),
    task_runner.Task(name: "worker", summary: "build the disk of a leased machine from its package lock", targets: ["worker-build"]),
    task_runner.Task(name: "worker-lock", summary: "resolve the packages of that disk again and rewrite its lock", targets: ["worker-lock"]),
    task_runner.Task(name: "worker-qualify", summary: "start the newest disk of a leased machine in QEMU and watch it work and end", targets: ["worker-qualify"]),
  ],
)

# A hook cannot set the script's bindings, and its environment writes can fail during `par-map`
# (https://github.com/laputa-systems/xsh/issues/266), so it records its signal in a file for the
# deferred `reraise`.
let scratch = root / ".work/tmp"
scratch.mkdir(parents: true)?
let interrupted = fs.temp_sibling(scratch / "boxes-tasks")?
defer task_runner.reraise(interrupted)

on SIGHUP [fs, process, error] {
  interrupted.write("HUP")
  exit 129
}

on SIGINT [fs, process, error] {
  interrupted.write("INT")
  exit 130
}

on SIGQUIT [fs, process, error] {
  interrupted.write("QUIT")
  exit 131
}

on SIGTERM [fs, process, error] {
  interrupted.write("TERM")
  exit 143
}

proc apply(name: Str) {
  task_runner.execute(catalog, root, name)
}

exit task_runner.run_cli(catalog, root, args, apply)?
