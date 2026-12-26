// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

use std::process::Command;

use serde_yaml_ng::Value;

fn verdict(workflow: &str, required: &[(&str, &str)], conditional: (&str, &str, &str, &str)) {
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

    let (job, selection, selected, result) = conditional;
    let step = &verdict["steps"][0];
    assert_eq!(
        jobs[job]["if"],
        format!("needs.classify.outputs.{selection} == 'true'")
    );
    assert_eq!(
        step["env"][selected],
        format!("${{{{ needs.classify.outputs.{selection} }}}}")
    );
    assert_eq!(
        step["env"][result],
        format!("${{{{ needs.{job}.result }}}}")
    );
    for (id, env) in required {
        assert_eq!(step["env"][env], format!("${{{{ needs.{id}.result }}}}"));
    }

    let run = |run_selected: &str, state: &str, wrong: Option<(&str, &str)>| {
        let mut command = Command::new("bash");
        command
            .args(["-c", step["run"].as_str().unwrap()])
            .env(selected, run_selected)
            .env(result, state)
            .envs(required.iter().map(|(_, env)| (*env, "success")));
        if let Some((env, state)) = wrong {
            command.env(env, state);
        }
        command.output().unwrap().status.success()
    };
    for (selection, passing) in [("true", "success"), ("false", "skipped"), ("", "")] {
        for result in ["success", "skipped", "failure", "cancelled", ""] {
            assert_eq!(
                run(selection, result, None),
                !selection.is_empty() && result == passing,
                "{job}: selected={selection:?}, result={result:?}"
            );
        }
    }
    for (_, env) in required {
        for state in ["skipped", "failure", "cancelled", ""] {
            assert!(
                !run("false", "skipped", Some((env, state))),
                "{env}: {state:?}"
            );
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
        ("prism", "run_prism", "RUN_PRISM", "PRISM"),
    );
}

#[test]
fn the_kernel_fortress_verdict_requires_every_selected_job() {
    verdict(
        include_str!("../../../../.github/workflows/v2-kernel-fortress.yml"),
        &[("classify", "CLASSIFY")],
        ("suites", "run_suites", "RUN_SUITES", "SUITES"),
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
    assert_eq!(
        selected("fast", "prism-sdk prism-kernel cli-table"),
        "suites=\n"
    );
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
            .strip_prefix("contains(inputs.suites, '")
            .and_then(|text| text.strip_suffix("')"))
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
