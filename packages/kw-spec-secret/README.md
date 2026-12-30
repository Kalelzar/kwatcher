# kw-spec-secret

Credentials for the integration suites of [kwspec](../kwspec/README.md): what a
`kwspec:live` argument is made with. The harness asks a secret store for them, as a
client of the SECRET protocol v0 ([SECRET.md](../protocol/src/secret/SECRET.md))
that is made of the framework: kw-amqp, and of kw-protocol `.client_registration`
and `.secret`.

```lisp
(require kw-spec-secret :use)

(defspec refresh-against-keycloak
    ((rt (kwspec:live live-refresh-token "kw-secret-test-user"))) ()
  "A refresh token is exchanged for a new one."
  ...)
```

`live-refresh-token USER` is a new refresh token of USER. The store has USER's
password, as the secret with the name USER. The harness gets it once, and for each
case has a test client of Keycloak make a token of it: the password grant, sent as a
`(passthrough)` sends a request.

Only an integration suite depends on this package. A visible suite does not need it,
and its harness then has no broker client in it.

## Setting it up

1. A client in the realm `local` of the Keycloak, for tests only, with "Direct access
   grants" on.
2. A user there, `kw-secret-test-user`, and its password in the secret store as the
   secret `kw-secret-test-user`.
3. A config, outside of git, as it has the logins:

   ```json
   {
     "driver": {
       "amqp": {
         "server": { "host": "broker.example", "port": 5672 },
         "credentials": { "username": "kwspec", "password": "..." }
       }
     },
     "keycloak": {
       "upstream": "https://auth.kalelzar.xyz",
       "client_id": "kwspec-test",
       "client_secret": "..."
     }
   }
   ```

4. The first run makes a key and says its kid. Allow-list that in the store for the
   secret, and run again:

   ```
   kw-spec-secret: made the key kwspec.ed25519; allow-list its kid in the secret store: 095b7a8a...
   ```

| Field | |
|---|---|
| `driver.amqp` | The broker, as in the config of any kwatcher application, but for `config.timeout`, in whose place is `timeout_ms` |
| `protocols.client_registration`, `protocols.secret` | As there. `protocols.secret.key_path` is from the directory of the config; without it the key is beside the config, `kwspec.ed25519` for `kwspec.json` |
| `keycloak.upstream` | An origin, `http://HOST[:PORT]` or `https://HOST[:PORT]` |
| `keycloak.realm` | `local` without it |
| `keycloak.client_id`, `keycloak.client_secret` | The test client; a public one has no secret |
| `timeout_ms` | How long to wait for the store, and then for Keycloak, looking up their names included; 30000 without it. The connections to the broker end with it, whatever the broker does |

A field that is not one of these is an error. The key is a file of 32 bytes that only
its owner can read; on Windows it has the permissions of its directory.

## Running

`test/live-specs` is a suite of [examples/kwspec-sut](../../examples/kwspec-sut) with
such an argument. From the top of the repo:

```
zig build install -Dkwspec-sut -Dtest-client
cd packages/kw-spec-secret/test/live-specs
dfl build harness
.dfl-cache/exe/.../zig-out/bin/harness --all --cases 1 --sut ../../../../zig-out/bin/kwspec-sut --secret-config ~/kwspec.json
```

`dfl build` says where the harness is. On Windows the SUT is `kwspec-sut.exe`.

Without a token the spec ends in `environment`, exit status 3, and no SUT starts. The
line before says why: a field of the config, a key that cannot be read, a secret that did
not come, or what Keycloak answered. A store says nothing to a client it does not know,
so "did not come" is one of three: no broker, no store, or a kid that is not allow-listed.
The harness talks to the broker through a port of its own on 127.0.0.1, so in the
framework's logs a broker that is not reached looks like one that ends the connection
or refuses the login; a warning beside them says why it was not reached.

No password or token is in what the harness writes, also not one that Keycloak gave
beside the refresh token.

## In a package

A package that depends on this one names the packages that both import too, as only the
root's dependencies are resolved: see
[test/live-specs/package.dfl](test/live-specs/package.dfl).

## Tests

- `dfl test`, here: the tests of the host files. The client talks to the test clients of
  kw-amqp and kw-cron, behind which the test plays the broker, the store and the timers.
- `zig build test`, in `zig`: builds the harness of `test/live-specs` and runs it with no
  config, with one that is wrong, where no broker listens, and with brokers that fall
  silent before and after the login. Each run has to end soon after `timeout_ms`.
