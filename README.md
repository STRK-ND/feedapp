# Curated Feeds

Curated Feeds is an Android-only RSS reader for power readers. It treats
your feed like a daily paper — one article per screen to triage, mono
datelines, hairlines instead of filled bars, time-grouped sections
instead of an infinite scroll.

Built with Flutter. Targets Android only — no iOS, macOS, Linux,
Windows, or web builds.

## Store screenshots

The Google Play listing art is produced from `logo.png` by
`python3 tool/generate_brand_assets.py` (see `docs/releasing.md`).

## Tests

Unit tests run with `flutter test`; the worker's suite with
`cd workers && npm test`. The worker's HTTP contract is verified offline by
`tool/api-contract.sh` against `workers/dev-server.mjs`
(see [`docs/testing/worker-contract.md`](docs/testing/worker-contract.md)).

## License

See `CHANGELOG.md` for the per-version changelog.
