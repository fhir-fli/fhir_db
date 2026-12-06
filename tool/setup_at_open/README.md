# Store setup at open (0.16.5, 2026-12-05)

`test/setup_at_open_test.dart`, run on 0.16.4 (`before_fix.log`): a save
and a transaction sent together to a store just opened waited 10 s, both
memory and file; the setup tables were not there after opening. 4 of 4
failed.

First attempt (`one_fail.log`): `prepareStore` awaited the first-use
setup itself. A save as a fresh store's first statement then waited
forever: that save had started the setup, its first statement opened
the database, and the open waited for the setup. 7 tests of the whole
suite timed out (that run's log was overwritten by the passing run; one
of the 7 run alone is `one_fail.log`).
`prepareStore` now runs each step directly.

After: the new test 4 of 4 (`after_fix.log`); the whole suite 86 passed
(`test_all.log`); fhir_r4_db's suite (fhir_r4 dev, `pubspec_overrides`
to this checkout) 511 passed (`r4db_test.log`).
