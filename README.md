# GitHub Actions Plugin

Provides GitHub Actions CI/CD integration for automating deployments and workflows in your Hyde projects.

## Features

- 🚀 **Workflow Management** - Create and manage GitHub Actions workflows
- 📦 **Auto-Deploy** - Automated Jekyll deployment to GitHub Pages
- ✅ **Status Monitoring** - Track workflow runs and build status
- 🔔 **Notifications** - Get notified of build success/failures
- 📝 **Workflow Templates** - Pre-configured workflows for common tasks

## Installation

```bash
hyde plugins market install hyde.github-actions
```

## Usage

### Commands

- `github-actions:init` - Initialize GitHub Actions workflow
- `github-actions:status` - Check workflow status
- `github-actions:deploy` - Trigger manual deployment

### Automatic Workflows

The plugin can create workflows for:
- **Build & Deploy** - Build Jekyll site and deploy to GitHub Pages
- **PR Preview** - Preview builds for pull requests
- **Link Checking** - Validate links in your content
- **Lighthouse** - Performance and SEO audits

## Permissions

- `log` - Write to logs
- `events` - React to Git events
- `storage` - Store workflow configs
- `ui` - Display workflow status
- `git` - Access Git repository
- `http` - Communicate with GitHub API
- `fs` - Read/write workflow files

## License

MIT
