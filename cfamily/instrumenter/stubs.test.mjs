// The tests of `instrument.test.mjs` again, without the real headers: what a
// session does when their precompiled header could not be made.
process.env.ATOMIS_TEST_STUBS = "1";
await import("./instrument.test.mjs");
