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
        include_str!("../../../../.github/workflows/v2-fast-product.yml"),
        &[
            ("classify", "CLASSIFY"),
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
        ],
    );
}

/// The two workspaces of Prism are each selected by their own suites, and
/// main's run is of the native one whatever changed.
#[test]
fn each_part_of_prism_is_selected_by_its_own_suites() {
    let workflow: Value = serde_yaml_ng::from_str(include_str!(
        "../../../../.github/workflows/v2-fast-product.yml"
    ))
    .unwrap();
    let outputs = &workflow["jobs"]["classify"]["outputs"];
    let is_one = |suite: &str| {
        format!("contains(format(' {{0}} ', steps.change.outputs.suites), ' {suite} ')")
    };
    let web = ["prism-kernel", "prism-rings", "prism-app", "prism-sdk"].map(is_one);
    let written = |output: &str| {
        let text = outputs[output].as_str().unwrap();
        text.split_whitespace().collect::<Vec<_>>().join(" ")
    };
    assert_eq!(
        written("run_prism"),
        format!("${{{{ {} }}}}", web.join(" || "))
    );
    assert_eq!(
        written("run_prism_native"),
        format!(
            "${{{{ github.event_name == 'push' || {} }}}}",
            is_one("prism-native")
        )
    );
}

#[test]
fn the_kernel_fortress_verdict_requires_every_selected_job() {
    verdict(
        include_str!("../../../../.github/workflows/v2-kernel-fortress.yml"),
        &[("classify", "CLASSIFY")],
        &[("suites", "run_suites", "RUN_SUITES", "SUITES")],
    );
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
    assert_eq!((lane.trim(), prism_suites), ("fast", "prism-app"));

    let workflow: Value = serde_yaml_ng::from_str(include_str!(
        "../../../../.github/workflows/v2-kernel-fortress.yml"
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
    assert_eq!(selected(lane.trim(), prism_suites), "suites=\n");
    assert_eq!(selected("fast", "prism-sdk prism-kernel"), "suites=\n");
    assert_eq!(selected("fast", "prism-native"), "suites=\n");
    assert_eq!(selected("fast", "keeper-extra"), "suites=\n");
    assert_eq!(selected("fast", "prism-app runner"), "suites=runner\n");
    assert_eq!(
        selected("fortress", "prism-app"),
        "suites=workspace enterprise\n"
    );

    let reusable: Value =
        serde_yaml_ng::from_str(include_str!("../../../../.github/workflows/v2-suites.yml"))
            .unwrap();
    for job in reusable["jobs"].as_mapping().unwrap().values() {
        let condition = job["if"].as_str().unwrap();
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
        } else {
            assert_eq!(selected("fast", suite), format!("suites={suite}\n"));
        }
    }
}
