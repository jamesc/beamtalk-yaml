# yaml-test-suite data

Test data from the [YAML test suite](https://github.com/yaml/yaml-test-suite),
`data` branch, commit `6ad3d2c62885d82fc349026c136ef560838fdf3d`.
Copyright (c) 2016 Ingy dot Net and the YAML test suite contributors, MIT licence.

Each case directory holds `in.yaml`, `===` (the case name), and `in.json` (the
expected value) or `error` (the input must be rejected). The suite's `test.event`,
`out.yaml` and `emit.yaml` files are left out: beamtalk-yaml exposes no event stream
and does not emit YAML in the suite's canonical form.

`known-failures.txt` lists the cases that do not pass yet. `test/yaml_suite_test.bt`
runs the suite and keeps that list exact. To refresh it after a fix, run `just test`
and copy the cases from `_build/yaml-suite-failures.txt`.
