# Using HealthBar

## Icon

The menu bar icon is a ring with one sector per checked service, at most 10. Sectors don't follow the list: clockwise from 12 o'clock, each problem status takes a share proportional to how many services have it (at least one sector), worst first, and green fills the rest.

| Colour | Status |
|---|---|
| green | `none` |
| orange | `minor` |
| red | `major` / `critical` |
| blue | maintenance |
| grey | not fetched (unreachable or still loading) |

With *Differentiate without color* on (System Settings → Accessibility → Display), the icon shows `!` in its centre when a service is down and `~` when one is degraded, and maintenance glyphs in the menu get a centre dot.

With *Show network status in the icon* on (Settings, off by default), a dot in the ring's centre shows the internet connection: green when any of the listed addresses replies to a ping, red when none does, grey before the first answer. They are pinged every 10 seconds; the addresses (up to 5, IPv4 or host names, 1.1.1.1 and 8.8.8.8 at first) are edited under the checkbox. With *Differentiate without color* on, `×` stands for no connection, and `!` or `~` takes the dot's place. If a network blocks ping, the dot is red while the services still read fine: list another address outside your network that replies.

## Menu

Eight and a half services show at once; the rest scroll. Services with problems come first, worst first, then unreachable ones; the rest follow the order in Settings. Rows keep their places while the menu is open. Each service row shows its status and opens the status page. A service with an active incident or a fetch error gets a third line with the first incident, how long ago it began if the page says so (and how many more), or the error; the first 8 are in its tooltip. A page that says all is operational while it lists an incident stays green, with the incident in that line. Under it a 30-day strip (one bar per day, worst component that day) and the uptime of its least available component. Hovering a bar lists that day's affected components with status and duration.

While a service is degraded or down, *Notify When Resolved* is in the menu: it sends one notification once every such service has recovered, those that fail meanwhile included. Choosing it again turns it off; quitting HealthBar forgets it. macOS asks for the permission the first time.

Without internet the menu says so in one row at the top, and the services show the status last read. That is when every service is unreachable and either the pinged addresses don't reply or macOS itself reports no connection.

Keyboard: the arrow keys move through the services (the row lights up and scrolls into view) and the items below; Return opens the service's page or runs the item. VoiceOver reads the icon's summary on the list, each service with its status, uptime or incident, and the items by name; VO-Space acts like Return.

## Settings

Menu → Settings… (⌘,); Escape closes it. The window can be made taller; it remembers its position and which groups are folded. Menu → About HealthBar shows the version.

- **Services**: a built-in list of about 120 developer-service status pages in groups (Git, CI; AI; Hosting, cloud; Databases; Packages; Monitoring; Auth, secrets, network; Email, messaging, media; Payments, commerce; Work tools); GitHub, OpenAI, Claude, Vercel and Supabase are checked by default. Check the ones to show. Services can also sit outside any group, at the top.
  - New Service… / the pencil after a service's address: address, name (empty takes the page's own) and group. The address is checked when the field loses focus (a green check means its status feed answers) and again on save. Delete… is in the same sheet, with a confirmation.
  - Watch, in the same sheet: the whole page, or selected components of it (say, only Actions on GitHub). Select All takes everything the filter finds, such as one region of a page with hundreds of components; the sheet can be made larger while the list is open. The worst of the selected ones sets the service's status, and the strip and the uptime count only them. The menu row and the list in Settings then read "GitHub 3 of 11", and problems of the other components are in its tooltip only. For a whole page the list in Settings says "all 11"; for an unchecked service this is read once per launch, when its row is first seen, and remembered. Components added to the page later are not selected. If a selected one disappears from the page, the whole page counts until you choose again. Pages that list no components, the cloud providers' among them, have no such choice.
  - New Group… / the pencil on a group: its name, and Delete…, which offers Delete Group Only (its services move out of the group) or Delete Group and Services.
  - Drag rows to reorder within a group, and groups among themselves. The context menu has Move Up, Move Down, Move to Group, Edit… and Delete…. Expand All / Collapse All folds the groups. The menu follows the order of the checked services, with problems moved to the top.
  - Click a group to fold or unfold it; double-click a service or a group to edit it.
  - Filter by name: the field above the list leaves only matching services, in their groups. Reordering is off meanwhile. Escape in the field clears it.
  - Keyboard: Tab into the list, arrows to move, Space to check a service or fold a group, Return to edit, Delete to delete, ⌘↑/↓ to move.
  - Deleted built-in pages stay deleted; pages added to the built-in list in later versions appear unchecked. The full list, with which pages publish uptime history: [SERVICES.md](SERVICES.md).
  - Import… / Export… save the whole configuration (services, groups, interval, network status settings) as JSON and load it back.
- **Check status every**: 30 seconds to 15 minutes. Pages are read with up to 8 requests at once; the rest wait their turn.
- **Launch at Login**.
- **Show network status in the icon**, and the addresses to ping: see [Icon](#icon).
- **Updates**: automatic checks and installs. Check for Updates… is in the menu.

Any Atlassian Statuspage or incident.io status page works, and so do the AWS, Azure, Azure DevOps, Google Cloud, Firebase, Google Workspace and Oracle Cloud ones; the platform is detected automatically. A page of your own works too if it serves the same JSON: [STATUS_API.md](STATUS_API.md). Changes apply at once. Settings live in the app's user defaults.

## Data sources

| What | Statuspage | incident.io | When |
|---|---|---|---|
| Status, incidents, components | `<url>/api/v2/summary.json` | same | every *Check status every* (1 minute by default) |
| Strip | `<url>/uptime_showcase?components=<ids>` (ids and names from the summary) | `<url>/proxy/<host>/component_impacts`, names from `<url>/proxy/<host>` | at launch, then hourly, and at once when the status changes |

Cloud providers with a format of their own are recognised by address and read in one request at the *Check status every* interval, without a strip:

| Page | Feed | Status |
|---|---|---|
| Google Cloud, Firebase, Google Workspace | `<url>/incidents.json` | incidents without an `end`: `SERVICE_OUTAGE` is an outage, the rest degraded |
| AWS | `https://health.aws.amazon.com/public/currentevents` | open events in any region: status 3 is an outage, 1 and 2 degraded |
| Oracle Cloud | `<url>/api/v2/status.json` | the page's own indicator; no incident list |
| Azure | `https://azure.status.microsoft/en-us/status/feed/` | an entry that lists affected services or regions is degraded; the feed has no severity, so never an outage |
| Azure DevOps | `<url>/_apis/status/health` | the page's overall health: `advisory` is maintenance, `degraded` degraded, `unhealthy` an outage |

An AWS event with no update for 7 days stays in the tooltip but no longer affects the status: AWS keeps some regional events open for months. So does an Azure entry without affected services or regions: those are notices, and some stay up for days.

The strip endpoints are the pages' own undocumented feeds; if one fails the previous strip stays (after Refresh there is none, and the strip is left out), and it is asked for again in 5 minutes, or in an hour if the page refused the request (HTTP 4xx except 429, too many requests). The platform is detected by `component_impacts` answering 404 on Statuspage hosts.
