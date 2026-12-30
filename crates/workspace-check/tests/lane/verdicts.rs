// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::process::Command;

use serde_yaml_ng::Value;

/// A job that runs when it is selected: its id, the output of `classify` that
/// says so, and what the verdict knows the two by.
type Conditional<'a> = (&'a str, &'a str, &'a str, &'a str);

fn verdict(workflow: &str, required: &[(&str, &str)], conditional: &[Conditional]) {
    let workflow: Value = serde_yaml_ng::from_str(workflow).unwrap();
    let jobs = workflow["jobs"].as_mapping().unwrap();
    let verdict = &jobs["verdict"];
    assert_eq!(verdict["if"], "${{ always() && !cancelled() }}");
    let needs = verdict["needs"].as_sequence().unwrap();
    assert_eq!(needs.len(), jobs.len() - 1);
    assert!(
        jobs.keys()
            .all(|job| job == "verdict" || needs.contains(job))
    );

    // Each job is one or the other, so none is waited for and not judged.
    assert_eq!(needs.len(), required.len() + conditional.len());
    let step = &verdict["steps"][0];
    for (job, selection, selected, result) in conditional {
        assert_eq!(
            jobs[*job]["if"],
            format!("needs.classify.outputs.{selection} == 'true'")
        );
        assert_eq!(
            step["env"][*selected],
            format!("${{{{ needs.classify.outputs.{selection} }}}}")
        );
        assert_eq!(
            step["env"][*result],
            format!("${{{{ needs.{job}.result }}}}")
        );
    }
    for (id, env) in required {
        assert_eq!(step["env"][env], format!("${{{{ needs.{id}.result }}}}"));
    }

    // What passes, but for `wrong`: every job there has to be, and the others
    // as `all` has them.
    let run = |all: (&str, &str), wrong: &[(&str, &str)]| {
        let mut command = Command::new("bash");
        command
            .args(["-c", step["run"].as_str().unwrap()])
            .envs(required.iter().map(|(_, env)| (*env, "success")));
        for (.., selected, result) in conditional {
            command.env(selected, all.0).env(result, all.1);
        }
        command.envs(wrong.iter().copied());
        command.output().unwrap().status.success()
    };
    let (ran, passed_over) = (("true", "success"), ("false", "skipped"));
    for all in [ran, passed_over] {
        assert!(run(all, &[]), "{all:?}");
        for (job, _, selected, result) in conditional {
            for (selection, passing) in [ran, passed_over, ("", "")] {
                for state in ["success", "skipped", "failure", "cancelled", ""] {
                    assert_eq!(
                        run(all, &[(selected, selection), (result, state)]),
                        !selection.is_empty() && state == passing,
                        "{job}: selected={selection:?}, result={state:?}, the others {all:?}"
                    );
                }
            }
        }
        for (_, env) in required {
            for state in ["skipped", "failure", "cancelled", ""] {
                assert!(!run(all, &[(env, state)]), "{env}: {state:?}");
            }
        }
    }
}

#[test]
fn the_fast_product_verdict_requires_every_selected_job() {
    verdict(
        include_str!("../../../../.github/workflows/fast-product.yml"),
        &[
            ("classify", "CLASSIFY"),
            ("rules", "RULES"),
            ("crates", "CRATES"),
            ("dependency-policy", "DEPENDENCY_POLICY"),
        ],
        &[
            ("prism", "run_prism", "RUN_PRISM", "PRISM"),
            (
                "prism-native",
                "run_prism_native",
                "RUN_PRISM_NATIVE",
                "PRISM_NATIVE",
            ),
            ("account", "run_account", "RUN_ACCOUNT", "ACCOUNT"),
        ],
    );
}

#[test]
fn the_kernel_fortress_verdict_requires_every_selected_job() {
    verdict(
        include_str!("../../../../.github/workflows/kernel-fortress.yml"),
        &[("classify", "CLASSIFY")],
        &[
            ("suites", "run_suites", "RUN_SUITES", "SUITES"),
            ("codex", "run_codex", "RUN_CODEX", "CODEX"),
            ("keeper", "run_keeper", "RUN_KEEPER", "KEEPER"),
        ],
    );
}

/// The command line and the keeper have workflows of their own, which a change
/// of either has to pass: the fortress calls each for that suite and its
/// verdict waits. A pull request starts no other run of them, no job of either
/// is passed over, and the command line is tested on each system it ships for.
#[test]
fn a_programs_own_workflow_is_what_its_change_has_to_pass() {
    let fortress: Value = serde_yaml_ng::from_str(include_str!(
        "../../../../.github/workflows/kernel-fortress.yml"
    ))
    .unwrap();
    for (suite, workflow) in [
        (
            "codex",
            include_str!("../../../../.github/workflows/codex-ci.yml"),
        ),
        (
            "keeper",
            include_str!("../../../../.github/workflows/keeper-ci.yml"),
        ),
    ] {
        let selected = &fortress["jobs"]["classify"]["outputs"][format!("run_{suite}")];
        let word = format!("contains(format(' {{0}} ', steps.change.outputs.suites), ' {suite} ')");
        assert_eq!(*selected, format!("${{{{ {word} }}}}"));
        let job = &fortress["jobs"][suite];
        assert_eq!(job["uses"], format!("./.github/workflows/{suite}-ci.yml"));

        let workflow: Value = serde_yaml_ng::from_str(workflow).unwrap();
        let events = workflow["on"].as_mapping().unwrap();
        assert!(events.contains_key("workflow_call") && !events.contains_key("pull_request"));
        for (name, job) in workflow["jobs"].as_mapping().unwrap() {
            assert!(job.get("if").is_none(), "{suite}: {name:?}");
        }
        if suite == "codex" {
            for (job, on) in [
                ("test", "ubuntu-latest"),
                ("test-windows", "windows-latest"),
                ("test-macos", "macos-latest"),
            ] {
                assert_eq!(workflow["jobs"][job]["runs-on"], on);
            }
        }
    }
}

/// A file `gofmt` cannot read it lists nowhere and says so by how it ends, and
/// a build that leaves the file out never reads it: the step fails for either.
#[cfg(unix)]
#[test]
fn a_file_gofmt_cannot_read_fails_as_one_it_would_change() {
    use std::os::unix::fs::PermissionsExt;

    let repository = super::Repository::new("gofmt");
    let folder = &repository.0;
    let stub = folder.join("gofmt");
    std::fs::write(&stub, "#!/bin/sh\nprintf '%s' \"$LISTS\"\nexit \"$ENDS\"\n").unwrap();
    std::fs::set_permissions(&stub, PermissionsExt::from_mode(0o755)).unwrap();
    let path = format!("{}:{}", folder.display(), std::env::var("PATH").unwrap());
    for (workflow, job) in [
        (
            include_str!("../../../../.github/workflows/codex-ci.yml"),
            "vet",
        ),
        (
            include_str!("../../../../.github/workflows/keeper-ci.yml"),
            "keeper",
        ),
    ] {
        let workflow: Value = serde_yaml_ng::from_str(workflow).unwrap();
        let steps = workflow["jobs"][job]["steps"].as_sequence().unwrap();
        let step = steps.iter().find(|step| step["name"] == "gofmt").unwrap();
        for (lists, ends, passes) in [("", "0", true), ("main.go\n", "0", false), ("", "2", false)]
        {
            let ran = Command::new("bash")
                .args(["-c", step["run"].as_str().unwrap()])
                .envs([("PATH", path.as_str()), ("LISTS", lists), ("ENDS", ends)])
                .output()
                .unwrap();
            assert_eq!(ran.status.success(), passes, "{job}: {lists:?}, {ends}");
        }
    }
}

#[test]
fn the_fortress_selects_only_suites_it_can_run() {
    let repository = super::Repository::new("fortress-suites");
    repository.write("web/prism/app/src/example.ts", "export {};\n");
    let (lane, _) = repository.lane();
    let generator = super::contracts_gen().to_str().unwrap();
    let affected = repository.check(&["affected", "--base", "main", "--contracts-gen", generator]);
    assert!(affected.status.success(), "{}", super::stderr(&affected));
    let affected = super::stdout(&affected);
    let prism_suites = affected
        .lines()
        .find_map(|line| line.strip_prefix("suites="))
        .unwrap();
    assert_eq!(
        (lane.trim(), prism_suites),
        ("fast", "prism-app prism-rings")
    );

    let workflow: Value = serde_yaml_ng::from_str(include_str!(
        "../../../../.github/workflows/kernel-fortress.yml"
    ))
    .unwrap();
    let classify = &workflow["jobs"]["classify"];
    let select = classify["steps"]
        .as_sequence()
        .unwrap()
        .iter()
        .find(|step| step["id"] == "select")
        .unwrap();
    let script = select["run"].as_str().unwrap();
    assert_eq!(
        classify["outputs"]["suites"],
        "${{ steps.select.outputs.suites }}"
    );
    assert_eq!(
        classify["outputs"]["run_suites"],
        "${{ steps.select.outputs.suites != '' }}"
    );
    assert_eq!(
        workflow["jobs"]["suites"]["with"]["suites"],
        "${{ needs.classify.outputs.suites }}"
    );

    let output = repository.0.join("github-output");
    let selected = |lane: &str, suites: &str| {
        std::fs::write(&output, "").unwrap();
        let run = Command::new("bash")
            .args(["-e", "-c", script])
            .env("LANE", lane)
            .env("CHANGED_SUITES", suites)
            .env("GITHUB_OUTPUT", &output)
            .output()
            .unwrap();
        assert!(run.status.success(), "{}", super::stderr(&run));
        std::fs::read_to_string(&output).unwrap()
    };
    assert_eq!(selected(lane.trim(), prism_suites), "suites=prism-rings\n");
    assert_eq!(selected("fast", "prism-app prism-kernel"), "suites=\n");
    assert_eq!(
        selected("fast", "prism-rings prism-kernel"),
        "suites=prism-rings\n"
    );
    assert_eq!(selected("fast", "prism-native"), "suites=\n");
    assert_eq!(selected("fast", "keeper-extra"), "suites=\n");
    assert_eq!(selected("fast", "prism-app runner"), "suites=runner\n");
    assert_eq!(
        selected("fortress", "prism-app"),
        "suites=workspace enterprise\n"
    );

    let reusable: Value =
        serde_yaml_ng::from_str(include_str!("../../../../.github/workflows/suites.yml")).unwrap();
    // A job runs by its suite's word, and one that several suites take something
    // from by each of theirs.
    // The fast lane has the native client, and in jobs of its own each of the
    // parts a change asks for, which run whole after the merge.
    let calls = |workflow: &str| {
        let workflow: Value = serde_yaml_ng::from_str(workflow).unwrap();
        serde_yaml_ng::to_string(&workflow["jobs"]).unwrap()
    };
    let elsewhere = [
        (
            "prism-native",
            calls(include_str!(
                "../../../../.github/workflows/fast-product.yml"
            )),
        ),
        (
            "parts",
            calls(include_str!("../../../../.github/workflows/full.yml")),
        ),
    ];
    let words = reusable["jobs"]
        .as_mapping()
        .unwrap()
        .values()
        .flat_map(|job| job["if"].as_str().unwrap().split(" || "));
    for condition in words {
        let suite = condition
            .strip_prefix("contains(format(' {0} ', inputs.suites), ' ")
            .and_then(|text| text.strip_suffix(" ')"))
            .unwrap();
        if ["workspace", "enterprise"].contains(&suite) {
            assert!(
                selected("fortress", "")
                    .split(['=', ' ', '\n'])
                    .any(|it| it == suite)
            );
        } else if let Some((_, jobs)) = elsewhere.iter().find(|(word, _)| *word == suite) {
            assert_eq!(selected("fortress", suite), selected("fortress", ""));
            assert!(
                jobs.lines()
                    .filter_map(|line| line.trim_start().strip_prefix("suites: "))
                    .any(|words| words.split(' ').any(|it| it == suite)),
                "{suite}"
            );
        } else {
            assert_eq!(selected("fast", suite), format!("suites={suite}\n"));
        }
    }
}
