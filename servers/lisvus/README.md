# L2JLisvus

[L2JLisvus](https://gitlab.com/TheDnR/l2j-lisvus), an L2J fork maintained since 2011, submodule
`sources/lisvus`. Chronicle 4: Scions of Destiny only; Java 25, built with Ant.

```bash
./l2server.sh lisvus    # CHRONICLE=ScionsOfDestiny
./l2server.sh up        # ready at "Registered on login as Server"
```

## Client protocol

C4 clients `656`-`665` (`MinProtocolRevision` / `MaxProtocolRevision` in `GameServer.properties`).

## Configuration

Configuration is in `*.properties` files: override e.g. `overrides/lisvus/game/config/Rates.properties`
(originals in `sources/lisvus/core/java/config/`). Always set by the entrypoint: the database connection,
the game server's `LoginHost`, `ExternalHostname` and `InternalHostname` (both = `EXTERNAL_HOST`, the address
sent to clients; behind Docker's NAT every client counts as internal) and the login server's
`AcceptNewGameServer = True`. The login and game tables, plus the empty `custom` tables, go into one
database, `lisvus`.

The game server gets its registration (`config/hexid.txt`) from the login server on the first start and
keeps it in the game state volume; no `RegisterGameServer` step is needed.

## Geodata

Not part of the repository. Put `XX_YY.l2j` files into `geodata/lisvus/`; every file there is loaded
(`TryLoadUnspecifiedRegions = True`), and regions without one allow movement without obstacles.

## GM

`./l2server.sh gm <login>` sets level `100` (`MasterAccessLevel` in `config/AccessLevels.properties`).
Accounts are created on the first login (`AutoCreateAccounts = True`).

## Fork with more fixes

[realratchet/L2JLisvus](https://github.com/realratchet/L2JLisvus) contains this repository's history plus its
own fixes (spawns, NPC movement for observers, line of sight, IPv6). To build it instead:

```bash
git submodule set-url sources/lisvus https://github.com/realratchet/L2JLisvus.git
git -C sources/lisvus fetch --depth 1 origin main
git -C sources/lisvus checkout FETCH_HEAD
./l2server.sh up
```
