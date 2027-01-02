// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A whole home in containers, each of its parts under a user of its own as
// a deployment has them: `cyfrd`, `cyfr-teller` and the carried Locus as
// they are built, the edge that ends TLS in front, and the world outside.
// They share a network that leads nowhere else. `cyfrd` and Locus are one
// machine on it, since Locus as a checkout builds it listens to its own
// machine alone.

import { execFileSync, spawn } from "node:child_process";
import { X509Certificate, createHash, createHmac, randomBytes } from "node:crypto";
import { chmod, copyFile, cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { fileURLToPath } from "node:url";

import { inventory, written } from "../../crates/teller/tests/custody-proof/scan.mjs";
import { until } from "../../web/prism/test/browser.mjs";

const ROOT = fileURLToPath(new URL("../..", import.meta.url));
let pinned;
/** The image that each part runs in. It is asked for where a container is started alone: a system that has none reads this file too. */
export const image = () => (pinned ??= execFileSync(join(ROOT, "scripts/lib/image-pin.sh"), ["Dockerfile", "node"], { encoding: "utf8" }).trim());
export const USERS = { cyfrd: 10001, teller: 10002, locus: 10003, world: 10004 };
/** Where a credential may go: the model, and what each chat app is reached at. */
const KEYED = ["api.openai.com", "api.telegram.org", "discord.com", "gateway.discord.gg", "gateway-slice.discord.gg", "graph.facebook.com"];
/** What the world answers as. */
export const OUTSIDE = ["dir.test", "wttr.in", ...KEYED];
/** Where the desktop app looks for a newer release. No home asks there. */
export const GITHUB = ["api.github.com", "github.com"];
export const HOME = "abcdefghijklmnop";
const SERVICE = "wrk_slice";
/** Every part, by the name its log goes by. */
export const PARTS = ["cyfrd", "teller", "locus", "world", "edge"];

/**
 * Runs a program to its end. One that fails ends the proof, unless `check` is
 * false, and is told of by what it was, which part it was for and how it
 * ended: never by what it wrote, nor by all it was told, some of which is a key.
 * Where one `hears` it, that is told each line of its error stream as it comes,
 * beside its input, which is then for `hears` to give.
 */
export async function run(command, args, { input, hears, check = true, ...options } = {}) {
  const child = spawn(command, args.map(String), { stdio: ["pipe", "pipe", "pipe"], ...options });
  const [out, err] = [[], []];
  child.stdout?.on("data", (piece) => out.push(piece));
  child.stderr?.on("data", (piece) => err.push(piece));
  child.stdin?.on("error", () => {});
  const goes = async () => {
    try {
      if (hears) for await (const line of createInterface({ input: child.stderr })) await hears(line, child.stdin);
    } finally {
      child.stdin?.end(input);
    }
  };
  const [code] = await Promise.all([new Promise((resolve, reject) => child.once("error", reject).once("close", resolve)), goes()]);
  const done = { code, stdout: Buffer.concat(out), stderr: Buffer.concat(err) };
  const named = args.indexOf("--name");
  const part = named < 0 ? "" : ` for ${args[named + 1]}`;
  if (check && code !== 0) throw new Error(`${command} ${args.slice(0, 2).join(" ")}${part}: exit ${code}`);
  return done;
}
/** Told to stop, it begins nothing more: what is under way ends as if it had failed, and is removed. */
let stopped;
for (const signal of ["SIGINT", "SIGTERM"]) process.once(signal, () => (stopped = new Error(`stopped by ${signal}`)));
const docker = (...args) => (stopped ? Promise.reject(stopped) : run("docker", args));
/** Resolves once every one of `works` has, and fails once each has ended, so that none goes on beside what a failure undoes. */
async function every(works) {
  const failed = (await Promise.allSettled(works)).find(({ status }) => status === "rejected");
  if (failed) throw failed.reason;
}
const text = async (done) => (await done).stdout.toString().trim();

/** The home's image whose programs, Prism and seed are the ones that run, where there is one. */
const HOMES = process.env.RELEASE_BOOT_IMAGE;
/** Locus's runner and role, and without an image the home's two programs as they are shipped, static, and Prism. What fails says why when it is run by itself. */
async function build() {
  const unheard = { cwd: ROOT, stdio: "ignore" };
  if (HOMES) await run("scripts/locus-bins.sh", ["build"], unheard);
  const home = HOMES ? {} : await homes(unheard);
  const [runner, role] = (await text(run("scripts/locus-bins.sh", ["pair"], { cwd: ROOT }))).split("\n");
  return { ...home, runner, role };
}
async function homes(unheard) {
  console.log("building cyfrd and cyfr-teller, Prism and Locus, which takes minutes the first time");
  const triple = (await text(run("rustc", ["-vV"]))).match(/^host: (.*)$/m)[1];
  const env = { ...process.env, RUSTFLAGS: "-C target-feature=+crt-static" };
  await every([
    run("cargo", ["build", "--locked", "--release", "-p", "cyfrd", "-p", "teller", "--bins", "--target", triple], { ...unheard, env }),
    run("npm", ["run", "build", "--prefix", "web/prism"], unheard),
    run("scripts/locus-bins.sh", ["build"], unheard),
  ]);
  const { target_directory: target } = JSON.parse(await text(run("cargo", ["metadata", "--no-deps", "--format-version", "1"], { cwd: ROOT })));
  const release = join(target, triple, "release");
  return { cyfrd: join(release, "cyfrd"), "cyfr-teller": join(release, "cyfr-teller") };
}

/** One certificate for every name there is, `names` among them, of an authority of the proof's own: the one in the folder `authority`, or else a new one. */
export async function certificates(folder, names, authority) {
  await mkdir(folder);
  const openssl = (...args) => run("openssl", args, { cwd: folder });
  const key = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"];
  if (authority) for (const file of ["root.key", "root.crt"]) await copyFile(join(authority, file), join(folder, file));
  else await openssl("req", "-x509", ...key, "-keyout", "root.key", "-out", "root.crt", "-days", 2, "-subj", "/CN=slice proof");
  await openssl("req", ...key, "-keyout", "tls.key", "-out", "tls.csr", "-subj", `/CN=${names[0]}`);
  await writeFile(join(folder, "names"), `subjectAltName=${[...new Set([...names, ...OUTSIDE, ...GITHUB])].map((name) => `DNS:${name}`).join(",")}\n`);
  await openssl("x509", "-req", "-in", "tls.csr", "-CA", "root.crt", "-CAkey", "root.key", "-CAcreateserial", "-days", 2, "-extfile", "names", "-out", "tls.crt");
  const { publicKey } = new X509Certificate(await readFile(join(folder, "tls.crt")));
  return {
    root: await readFile(join(folder, "root.crt"), "utf8"),
    /** How a browser names the one key it is to believe. */
    spki: createHash("sha256").update(publicKey.export({ type: "spki", format: "der" })).digest("base64"),
  };
}

/** What a home at the name `host`, its teller and its Locus are told as they begin. Its Locus listens to its own machine alone, at `port`. */
export function told({ id, host, directory, root, port = 4200 }) {
  const secret = randomBytes(32).toString("hex");
  const description = {
    version: 1,
    home_id: id,
    folder: "/home/cyfr",
    teller: "/run/teller/teller.sock",
    directory: `https://${directory}`,
    directory_roots: [root],
    listeners: { home: { socket: "/run/home/http.sock", hosts: [host] } },
    prism: "/prism",
    seed: "/seed",
    private_hosts: ["wttr.in", ...KEYED],
    status_fd: 5,
    locus: { address: `127.0.0.1:${port}`, service: SERVICE, identities: "/run/cyfr-locus/locus.json", secret },
  };
  // What Locus knows the home by.
  const known = { memory_bytes: null, processors: null, secret, v: 1 };
  const policy = { private_hosts: KEYED, certificate_roots: [root] };
  const environment = Object.entries({
    LOCUS_RUNTIME_SERVICE_ID: SERVICE,
    LOCUS_RUNTIME_BIND: "127.0.0.1",
    LOCUS_RUNTIME_PORT: port,
    LOCUS_LOG_LEVEL: "warning",
    LOCUS_LOG_FORMAT: "json",
    SSL_CERT_FILE: "/tls/root.crt",
    TMPDIR: "/tmp",
  }).map(([setting, value]) => `${setting}=${value}`);
  return { secret, description, known, policy, environment };
}

/** What each end of the container `name` is with, from now on, in order. It is listened for: of what is over, Docker keeps the last of the whole machine's alone. */
function endsOf(name) {
  const ends = [];
  const told = spawn("docker", ["events", "--since", "1m", "--filter", `container=${name}`, "--filter", "event=die", "--format", '{{index .Actor.Attributes "exitCode"}}'], { stdio: ["ignore", "pipe", "ignore"] });
  told.once("error", () => {});
  createInterface({ input: told.stdout }).on("line", (code) => ends.push(Number(code)));
  // Nothing waits for it, and it goes with whoever listens.
  told.unref();
  told.stdout.unref();
  process.once("exit", () => told.kill());
  return ends;
}

/** Builds and starts it all, and resolves once the home says it is ready. What did not start is removed, unless it is to be `kept`. The home is at the name `host`, by the id `id`, and asks the account directory at the name `directory`: the world's, or one that whoever asks for another starts beside. Of two, the second takes the first one's `authority`. */
export async function stack({ kept = false, host = "home.test", id = HOME, directory = "dir.test", authority } = {}) {
  const built = await build();
  const name = `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-slice-${process.pid}-${host.split(".")[0]}`;
  const label = ["--label", `cyfr-slice=${name}`];
  const scratch = await mkdtemp(join(process.env.TMPDIR || "/var/tmp", `${process.env.PROOF_RUN_PREFIX ?? ""}cyfr-slice-`));

  /** Removes all there is of it, whatever of that fails, and fails with what did. */
  async function remove() {
    const failed = [];
    const tries = (work) => work.catch((why) => void failed.push(why));
    for (const [listing, removing] of [[["ps", "-a"], ["rm", "-f"]], [["volume", "ls"], ["volume", "rm"]], [["network", "ls"], ["network", "rm"]]]) {
      const ids = await tries(text(run("docker", [...listing, "-q", "--filter", `label=cyfr-slice=${name}`])));
      if (ids) await tries(run("docker", [...removing, ...ids.split("\n")]));
    }
    await tries(rm(scratch, { recursive: true, force: true }));
    if (failed.length > 0) throw new AggregateError(failed, `not all that is labelled cyfr-slice=${name} was removed: ${failed.map(({ message }) => message).join(", ")}`);
  }

  try {
    // Copies every user may read, whatever this one's umask is.
    const files = {
      built: Object.entries(built),
      proof: ["edge.mjs", "world.mjs", "asked.mjs", "chats.mjs", "model.mjs", "websocket.mjs"].map((file) => [file, fileURLToPath(new URL(file, import.meta.url))]),
    };
    files.proof.push(["scan.mjs", join(ROOT, "crates/teller/tests/custody-proof/scan.mjs")]);
    files.proof.push(["directory_wire.json", join(ROOT, "contracts/vectors/directory_wire.json")]);
    for (const [folder, held] of Object.entries(files)) {
      await mkdir(join(scratch, folder));
      for (const [file, from] of held) {
        await copyFile(from, join(scratch, folder, file));
        await chmod(join(scratch, folder, file), 0o755);
      }
    }
    if (HOMES) {
      // The very bytes that would be deployed.
      const held = await text(docker("create", ...label, HOMES));
      for (const program of ["cyfrd", "cyfr-teller"]) await docker("cp", `${held}:/usr/local/bin/${program}`, join(scratch, "built"));
      for (const share of ["prism", "seed"]) await docker("cp", `${held}:/usr/share/cyfr/${share}`, join(scratch, share));
      await docker("rm", held);
    } else {
      await cp(join(ROOT, "web/prism/dist"), join(scratch, "prism"), { recursive: true });
      // The seed as a release lays it out.
      for (const laid of ["entries", "aqua"]) await cp(join(ROOT, "seed", laid), join(scratch, "seed", laid), { recursive: true });
    }
    const { root, spki } = await certificates(join(scratch, "tls"), [host, directory], authority);
    await run("chmod", ["-R", "a+rX", scratch]);
    const given = (...folders) => folders.flatMap((folder) => ["-v", `${join(scratch, folder)}:/${folder}:ro`]);
    const volume = (role, at) => ["-v", `${name}-${role}:${at}`];

    // Any network of its own will do, as long as nothing has it yet.
    let net;
    for (let tries = 0; net === undefined; tries++) {
      const [one, two] = randomBytes(2);
      const made = await run("docker", ["network", "create", "--internal", ...label, "--subnet", `10.${one}.${two}.0/24`, `${name}-net`], { check: false });
      if (made.code === 0) net = `10.${one}.${two}`;
      else if (tries === 9) throw new Error(`docker network create: exit ${made.code}, ten times`);
    }
    const own = (last) => ["--network", `${name}-net`, "--ip", `${net}.${last}`];
    const [world, edge] = [`${net}.2`, `${net}.3`];

    const { secret, description, known, policy, environment } = told({ id, host, directory, root });

    // What an operator does before anything starts. The folder of the
    // teller's socket hands its group, the home's, to the socket in it. Who
    // Locus says it is has a volume of its own, which the home and the teller
    // read.
    const { cyfrd, teller } = USERS;
    const roles = ["home", "teller", "run-teller", "run-home", "locus", "identities"];
    const volumes = roles.flatMap((role) => volume(role, `/v/${role}`));
    for (const role of roles) await docker("volume", "create", ...label, `${name}-${role}`);
    const script = `
      mkdir -m 0700 /v/locus/homes
      mkdir -m 0755 /v/locus/public
      node -e 'const { policy, description, known } = JSON.parse(require("fs").readFileSync(0)); const put = (at, it) => require("fs").writeFileSync(at, JSON.stringify(it), { mode: 0o600 }); put("/v/teller/policy.json", policy); put("/v/run-home/description.json", description); put("/v/locus/homes/${id}.json", known);'
      chmod 0400 /v/run-home/description.json /v/locus/homes/${id}.json
      chown -R ${USERS.locus}:${USERS.locus} /v/locus /v/identities && chmod 0711 /v/locus && chmod 0755 /v/identities
      chown -R ${teller}:${teller} /v/teller && chmod 0700 /v/teller
      chown -R ${cyfrd}:${cyfrd} /v/home /v/run-home && chmod 0700 /v/home && chmod 0750 /v/run-home
      chown ${teller}:${cyfrd} /v/run-teller && chmod 2770 /v/run-teller`;
    await run("docker", ["run", "--rm", "-i", ...volumes, image(), "sh", "-ec", script], { input: JSON.stringify({ policy, description, known }) });

    // The link that sets the home up, which its operator is given once: as the
    // home's own user, while nobody serves it. What it says is not said again.
    const operator = ["run", "--rm", ...label, "--network", "none", "--user", `${cyfrd}:${cyfrd}`, "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--read-only"];
    const reads = [...given("built"), ...volume("home", "/home/cyfr"), ...volume("run-home", "/run/home")];
    const setup = await text(docker(...operator, ...reads, image(), "/built/cyfrd", "admin", "setup-link", "--description", "/run/home/description.json"));
    if (!setup.startsWith(`https://${host}/setup#`) || !/#[0-9a-f]{64}$/.test(setup)) throw new Error("cyfrd admin setup-link answered with what is no link of the home's");

    /** Starts one part, which holds no right and writes in no place but its own. */
    const start = (role, user, options, ...command) =>
      docker("run", "-d", "--name", `${name}-${role}`, ...label, "--user", user, "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "--read-only", ...options, image(), ...command);
    const low = ["--sysctl", "net.ipv4.ip_unprivileged_port_start=0"];
    // Its standard input is its keeper's, and stays open. It is given its
    // own settings and nothing of this container's.
    await start("locus", `${USERS.locus}:${USERS.locus}`, ["-i", ...own(5), "--tmpfs", "/tmp:mode=1777", ...given("built", "tls"), ...volume("locus", "/locus"), ...volume("identities", "/locus/public")], "env", "-i", ...environment, "/built/role", "role", "runtime", "--runner", "/built/runner", "--locus", "/locus");
    const ends = endsOf(`${name}-teller`);
    await every([
      start("world", `${USERS.world}:${USERS.world}`, [...own(2), ...low, ...given("proof", "tls"), ...OUTSIDE.flatMap((name) => ["--network-alias", name]), "-e", "NODE_EXTRA_CA_CERTS=/tls/root.crt"], "node", "/proof/world.mjs", "/tls", "/proof/directory_wire.json"),
      // It ends by itself while nobody asks it anything, and is there again as a deployment has it.
      start("teller", `${teller}:${teller}`, [...own(4), "--restart", "always", "--memory", "128m", "--memory-swap", "128m", ...given("built"), ...volume("teller", "/teller"), ...volume("run-teller", "/run/teller"), ...volume("identities", "/run/cyfr-locus:ro")], "/built/cyfr-teller", "--dir", "/teller", "--socket", "/run/teller/teller.sock", "--home-uid", cyfrd, "--locus-identities", "/run/cyfr-locus/locus.json"),
      // Its status goes where its log does, on a descriptor of its own.
      start("cyfrd", `${cyfrd}:${cyfrd}`, ["--network", `container:${name}-locus`, ...given("built", "prism", "seed"), ...volume("home", "/home/cyfr"), ...volume("run-teller", "/run/teller"), ...volume("run-home", "/run/home"), ...volume("identities", "/run/cyfr-locus:ro")], "sh", "-c", "exec /built/cyfrd serve --description /run/home/description.json 5>&1"),
      // The daemon's own user, let in by the socket's group.
      start("edge", `0:${cyfrd}`, [...own(3), ...low, "--network-alias", host, ...given("proof", "tls"), ...volume("run-home", "/run/home")], "node", "/proof/edge.mjs", "/tls", "/run/home/http.sock"),
    ]);

    /**
     * What the shell's `reads` writes in a container of its own, given `input`,
     * while a part stands still, unless that has ended: from when the container
     * is ready to read until it has read, however long Docker takes to start it
     * and to clear it away. A home that has not run for some seconds has lost
     * its lease, and ends. The container is on no network: one that comes or
     * goes has a browser drop what it is loading.
     */
    const still = async (role, options, reads, input) => {
      const part = `${name}-${role}`;
      const runs = (await text(docker("inspect", "-f", "{{.State.Running}}", part))) === "true";
      let stands = false;
      const hears = async (word, stdin) => {
        if (word === "ready") {
          if (runs) await docker("pause", part);
          stands = runs;
          stdin.end(input);
        } else if (word === "read" && stands) {
          await docker("unpause", part);
          stands = false;
        }
      };
      try {
        return await run("docker", ["run", "--rm", "-i", "--network", "none", ...options, image(), "sh", "-c", `echo ready >&2; ${reads} && echo read >&2`], { hears });
      } finally {
        if (stands) await docker("unpause", part);
      }
    };
    const steer = async (path, body = {}) => (await fetch(`http://${world}:8080${path}`, { method: "POST", body: JSON.stringify(body) })).json();
    const whole = {
      name,
      setup,
      /** What `docker run` is given to start another beside them: it is removed with them, reaches them by their names, and reads the authority and the certificate at `/tls`. */
      beside: [...label, "--network", `${name}-net`, ...given("tls")],
      /** Has a container that is beside another home be beside this one too, under the name `alias` where it has one. */
      joins: (container, alias) => docker("network", "connect", ...(alias ? ["--alias", alias] : []), `${name}-net`, container),
      authority: join(scratch, "tls"),
      flags: [`--host-resolver-rules=MAP ${host} ${edge}, MAP dir.test ${world}`, `--ignore-certificate-errors-spki-list=${spki}`],
      remove,
      /** How a part stands, how much it wrote and which of `wanted`, by name: never what it wrote. */
      async report(role, wanted) {
        const stands = await text(docker("inspect", "-f", "{{.State.Status}}, exit {{.State.ExitCode}}{{if .State.OOMKilled}}, out of memory{{end}}", `${name}-${role}`));
        const log = await whole.log(role);
        const lines = log.toString().split("\n").length - 1;
        const before = role === "teller" && ends.length > 0 ? `, having ended with ${ends.join(", ")}` : "";
        return `${role}: ${stands}${before}; it wrote ${lines} lines, ${log.length} bytes; ${heldIn(log, wanted).join(", ") || "no secret"} in them`;
      },
      /** All a part wrote. */
      async log(role) {
        // What it wrote is not said either where Docker fails to say it all.
        const { code, stdout, stderr } = await run("docker", ["logs", `${name}-${role}`], { check: false });
        if (code !== 0) throw new Error(`the log of ${role} was not collected: exit ${code}`);
        return Buffer.concat([stdout, stderr]);
      },
      /** Fails unless each end the teller had was one by itself, for want of anything asked of it. It is started again whatever it ended by, so nothing else need show that it dies over and over. */
      async rested() {
        const starts = async () => Number(await text(docker("inspect", "-f", "{{.RestartCount}}", `${name}-teller`)));
        await until("an end of the teller for each time it was started again", async () => ends.length >= (await starts()));
        if (ends.some((code) => code !== 0)) throw new Error(`the teller ended with ${ends.join(", ")}, and was to end with 0 alone`);
      },
      /** The world's requests so far, and what is done to it. */
      asked: () => steer("/asked"),
      release: () => steer("/release"),
      /** Its person writes to the bot of each chat app. To Discord's, `closing` closes the bot's socket first, with that code; to WhatsApp's, `forged` has it signed by somebody else. */
      telegram: (text) => steer("/telegram", { text }),
      discord: (text, { closing } = {}) => steer("/discord", { text, closing }),
      whatsapp: (text, { forged } = {}) => steer("/whatsapp", { text, forged }),
      /** Its person sets the app up with Meta: the address and the word they were shown, and the secret Meta signs with. Answers what the address said when Meta asked it. */
      subscribes: (app) => steer("/subscribes", app),
      /** Who the first process of a part runs as: its real, effective, saved and file system users. */
      async users(role) {
        const status = await text(docker("exec", `${name}-${role}`, "cat", "/proc/1/status"));
        return status.match(/^Uid:\s*(.*)$/m)[1].split(/\s+/).map(Number);
      },
      /** What of `wanted` the first process of a part holds in its memory, all of it read while it stands still. */
      async memory(role, wanted) {
        const options = ["--pid", `container:${name}-${role}`, "--privileged", "--user", 0, ...given("proof")];
        return JSON.parse(await text(still(role, options, "node /proof/scan.mjs 1", written(wanted))));
      },
      /** Every file of the home's folder, one after another, all of them read while the home stands still or has ended: a log that is written to as it is read is not read whole. */
      async folder() {
        return (await still("cyfrd", volume("home", "/v:ro"), "cat && tar -C /v -cf - .")).stdout;
      },
      /** Asks the home to end, and answers what it ended with. */
      async stop() {
        await docker("kill", "--signal", "TERM", `${name}-cyfrd`);
        return Number(await text(docker("wait", `${name}-cyfrd`)));
      },
      start: () => docker("start", `${name}-cyfrd`),
      /** Waits until a part wrote `line` for the `times`th time. One that ended before it did never will. */
      async says(role, line, times = 1) {
        await until(`${line} by the ${role}`, async () => {
          const running = await text(docker("inspect", "-f", "{{.State.Running}}", `${name}-${role}`));
          if ((await whole.log(role)).toString().split(line).length > times) return true;
          if (running !== "true") throw new Error(`the ${role} ended before it said ${line}`);
          return false;
        });
      },
    };
    await every([whole.says("world", '"listening"'), whole.says("edge", '"listening"'), whole.says("locus", "runtime ready"), whole.says("cyfrd", '"t":"ready"')]).catch(async (why) => {
      const key = createHmac("sha256", Buffer.from(secret, "hex")).update(`cyfr-locus/v1/runtime\n${SERVICE}`).digest("hex");
      const own = inventory({ "the secret of Locus": secret, "the key it gives its runtime": key });
      for (const role of PARTS) console.error(await whole.report(role, own).catch(String));
      throw why;
    });
    return whole;
  } catch (why) {
    if (kept) console.error(keeping(name));
    else await remove().catch((also) => {
      throw new AggregateError([why, also], `${why.message}\n${also.message}`);
    });
    throw why;
  }
}

/** Says where to look at what is kept. */
export const keeping = (name) => `kept, with what each part wrote: docker ps -a --filter label=cyfr-slice=${name}`;
/** Which of `wanted` is in `bytes`. */
export const heldIn = (bytes, wanted) => Object.keys(wanted).filter((form) => bytes.includes(wanted[form]));
