# Security Policy

## Supported versions

Only the latest release and the latest commit on `main` are supported. This is
a hobby project with one maintainer, so older versions get no backported fixes.
Update before reporting anything.

## Reporting a vulnerability

Please report security issues privately rather than in a public issue.

Use [GitHub's private vulnerability reporting](https://github.com/chachasmooth/Encore/security/advisories/new),
which is the preferred route.

Please include what the issue is, how to reproduce it, and what an attacker
could achieve. You'll get an acknowledgement within a few days. This is a hobby
project maintained in spare time, so please be patient with fix timelines. I
take credible reports seriously, and you'll be credited in the advisory
unless you'd rather not be.

## Threat model

Encore is worth thinking about carefully, because of what it handles:

- **It captures your screen.** The host app requires Screen Recording
  permission and reads the contents of a display. Anything that could cause
  those frames to reach an unintended destination is a serious bug.
- **It opens a network listener.** The host advertises itself over Bonjour and
  accepts connections. Anything that can connect can see the extended desktop.
  Access is gated by a twelve character code shown on the host, which becomes the TLS
  pre-shared key for the connection, so a peer without it cannot complete the
  handshake and never receives a frame. Weaknesses in that pairing are the most
  security-relevant part of the project.
- **The code is twelve random characters, generated per session.** That is
  about 59 bits, long enough that guessing it from a captured handshake is not
  practical in the life of a session. The connection also uses an ephemeral key
  exchange, so learning a code later does not decrypt traffic recorded earlier.
  Versions up to 0.3.0 used six digits and had neither property.
- **It uses private system API.** This is a stability and compatibility risk
  rather than a security one. The calls create a display and do not elevate
  privileges, though it is still worth knowing about.

Encore does not phone home, collect analytics, or make outbound network
connections other than to a client Mac you have paired with.

## Out of scope

- The fact that Encore relies on undocumented Apple API. This is a known,
  documented design constraint. See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
- Anything requiring an attacker to already have admin access to your Mac.
- Ad-hoc signing. Releases are not notarized and Gatekeeper says so. That is a
  documented trade-off rather than a defect, and the installer is short enough
  to read before running.
