# Mac pilot activation

The workload inventory selects the Linux controller, its active lanes and its
Mac profile. The workstation is outside the OpenRC deployment engine. Install
its LaunchAgent in the existing Aqua session. Keep the signed helper, media
script, private golden and ownership directory. The worker uses no App
files. Other tailnet users must be unable to control VMs. Use a dedicated
trust root with server identity m1-max and client CN `operator:controller`.
Keep each private key on its own machine. Check expiry on both sides
before deployment. Rotate the current pair together before 2027-03-17.
The per-repository registration files are root-only host inputs alongside
the App key and TLS identity.

From the IaC checkout, render the worker input from the selected pilot.
The matching Mac binary is the locked Niceforge dist build of smolrunners
at the selected revision. Verify its digest after installation.

```sh
umask 077
mkdir -p .work/tmp
jaq --from toml -er '.environments[]|select(.name=="pilot")|.config[]|select(.path=="/etc/smolrunners/pilot.toml")|.content' inventory/workloads/smolrunners.toml > .work/tmp/pilot.toml
jaq --from toml --to toml '{listen:.mac_worker.address,tls_dir:"/Users/josh/.config/smolrunners/worker-tls",host,profile}' .work/tmp/pilot.toml > .work/tmp/worker.toml
install -m 0755 ../niceforge/smolrunners/target/dist/smolrunners "$HOME/.local/libexec/smolrunners/worker"
install -m 0600 .work/tmp/worker.toml "$HOME/.config/smolrunners/worker.toml"
install -m 0600 render/smolrunners/com.smolrunners.worker.plist "$HOME/Library/LaunchAgents/com.smolrunners.worker.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.smolrunners.worker.plist"
```

Before first activation drain the local coordinator, record its previous
configuration, stop it and check the Mac for owned machines and remaining
adapter processes. Match all active lanes and the profile exactly before moving
their sessions. Keep the Mac coordinator fenced across re-login while the Linux
controller owns the lanes and the single VM slot. For
a controller-only artifact use the Niceforge pinned x86_64 dist build with
`SMOLRUNNERS_BUILD_RELEASE` set to the first twelve source revision digits.
Package just bin/smolrunners and bin/smolrunners-adapter with
`bin/iac package smolrunners:pilot` and entry `bin/smolrunners`. Match both
digests against inventory, then deploy with `bin/iac deploy smolrunners:pilot
--artifact DIR --yes`. Check release on /readyz and require /operationalz
to report a connected session and verified VM before dispatch.

For rollback drain the Linux controller and reconcile every runner and
owned machine before stopping its OpenRC service. Disable its automatic
restart before restoring the Mac coordinator. Boot out the worker only
after confirming no job remains. Preserve attempt logs and both controller
state directories. The controller cannot safely reuse an old attempt ID.
