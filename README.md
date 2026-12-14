# Zwarm documentation

The user documentation of Zwarm, a web app that runs a Docker Swarm, as a
[Mintlify](https://mintlify.com) site in English and Indonesian.

The image is on Docker Hub as [`terrificci/zwarm`](https://hub.docker.com/r/terrificci/zwarm). Install it
with one command on a Linux server:

```bash
curl -fsSL https://raw.githubusercontent.com/terrific-ci/zwarm/main/install.sh | sudo sh
```

Or deploy [`zwarm.yml`](zwarm.yml) on a swarm you already run. See [Install](install/install.mdx).

## Preview

```bash
npx mint dev            # http://localhost:3000
npx mint broken-links
```

## Layout

- `docs.json`: navigation, theme and links
- `index.mdx`, `get-started/`, `install/`, `services/`, `data/`, `servers/`, `access/`, `releases/`,
  `security/`, `notifications/`, `team/`: the guide in English
- `id/`: the same pages in Indonesian
- `images/`: screenshots, shared by both languages

`changelog.mdx`, `id/changelog.mdx`, `zwarm.yml` and `install.sh` are written by the release workflow on every
release. Edits to them are overwritten.

Pages are MDX. Link between pages with root-relative paths without the extension (`/services/edit`, or
`/id/services/edit` from an Indonesian page), and keep `<` and `{` inside backticks in prose. Change a page
in both languages.

## Contributing

Enable the repository's hooks once after cloning:

```bash
git config core.hooksPath .githooks
```
