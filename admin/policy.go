package main

import (
	"regexp"
	"strings"
)

// Action is what a command does, as far as the roles care.
type Action int

const (
	ActionOther Action = iota
	ActionWhitelistAdd
	ActionWhitelistRemove
)

// commandGroup is a set of commands one role gets, as the pages show it.
type commandGroup struct {
	Label    string
	Role     Role
	Commands []string
	Note     string
}

// commandGroups is THE list of who may run what: classify reads it, and the
// RCON and profile pages show the part a user's role covers ("commands"
// partial). DENY BY DEFAULT: a command on no list needs Admin, so a mod's
// command does too until it is added here.
//
// Readonly entries match exactly (any arguments for help and list); the
// rest match on the first word, with any arguments. The Invites entries are
// for show: classify matches the whitelist forms itself.
var commandGroups = []commandGroup{
	{Label: "Look", Role: RoleReadonly, Commands: []string{"help", "list", "banlist", "seed", "whitelist list"}},
	{Label: "Whitelist", Role: RoleInvites, Commands: []string{"whitelist add <player>", "whitelist remove <player>"}, Note: invitePolicy},
	{Label: "Players", Role: RoleServer, Commands: []string{
		"whitelist", "kick", "ban", "pardon", "gamemode", "defaultgamemode", "spawnpoint",
		"tp", "teleport", "give", "clear", "effect", "enchant", "xp", "experience", "kill",
		"advancement", "recipe", "attribute",
	}},
	{Label: "Chat", Role: RoleServer, Commands: []string{"say", "tell", "msg", "w", "tellraw", "title"}},
	{Label: "World", Role: RoleServer, Commands: []string{
		"time", "weather", "difficulty", "gamerule", "setworldspawn", "worldborder", "locate",
		"save-all", "save-on", "save-off",
	}},
	// chunky (mc3), spark (mc3), Chunk Pregenerator (mc5)
	{Label: "Mods", Role: RoleServer, Commands: []string{"chunky", "spark", "pregen"}},
	// Left off every list on purpose, as ways to run other commands or to op
	// someone: execute, function, schedule, reload, and setblock, fill,
	// clone, summon and data, which can make or fill a command block.
	{Label: "Everything else", Role: RoleAdmin, Commands: []string{"op", "deop", "stop", "ban-ip", "pardon-ip", "execute", "…"},
		Note: "Any command on no other list, including ones a mod adds."},
}

// commandsData is the "commands" partial: what u may run, and for an
// Invites user, how many free adds are left today.
type commandsData struct {
	Role     Role
	Groups   []commandGroup
	ShowAdds bool
	AddsLeft int
}

// commandsFor is the panel for u holding role (on some world).
func (s *server) commandsFor(u User, role Role) commandsData {
	return commandsData{role, commandsFor(role), role == RoleInvites, s.store.freeAddsLeft(u.ID)}
}

// commandsFor is the groups role may use, lowest first.
func commandsFor(role Role) []commandGroup {
	var out []commandGroup
	for _, g := range commandGroups {
		if g.Role <= role {
			out = append(out, g)
		}
	}
	return out
}

var readonlyCommands, serverCommands = map[string]bool{}, map[string]bool{}

func init() {
	for _, g := range commandGroups {
		for _, c := range g.Commands {
			switch g.Role {
			case RoleReadonly:
				readonlyCommands[c] = true
			case RoleServer:
				serverCommands[c] = true
			}
		}
	}
}

var playerName = regexp.MustCompile(`^[A-Za-z0-9_]{3,16}$`)

// classify says which role a command needs and, for the whitelist, which
// player it is about.
func classify(command string) (need Role, action Action, player string) {
	f := strings.Fields(command)
	if len(f) == 0 {
		return RoleAdmin, ActionOther, ""
	}
	// Read the root as the server would: it drops a leading "/" (so "//op"
	// arrives as "/op" and runs op), and any namespace ("minecraft:op").
	root := strings.ToLower(strings.TrimLeft(f[0], "/"))
	if i := strings.LastIndex(root, ":"); i >= 0 {
		root = root[i+1:]
	}
	// Text that runs a command when clicked (tellraw, a book from give, a
	// dialog) runs it as whoever clicks, so an op's click could op its
	// author. Any command that could carry one needs Admin, whatever it is:
	//   - the words themselves;
	//   - "interpret", which renders stored data as text, click events and all;
	//   - any backslash, since JSON and SNBT escapes can spell the words
	//     without containing them. No everyday command needs one.
	if strings.ContainsRune(command, '\\') {
		return RoleAdmin, ActionOther, ""
	}
	lower := strings.ToLower(command)
	for _, s := range []string{"click_event", "clickevent", "run_command", "interpret"} {
		if strings.Contains(lower, s) {
			return RoleAdmin, ActionOther, ""
		}
	}
	switch {
	case root == "help", root == "list",
		len(f) == 1 && readonlyCommands[root],
		len(f) == 2 && readonlyCommands[root+" "+strings.ToLower(f[1])]:
		return RoleReadonly, ActionOther, ""
	case root == "whitelist" && len(f) == 3 && playerName.MatchString(f[2]) && strings.EqualFold(f[1], "add"):
		return RoleInvites, ActionWhitelistAdd, f[2]
	case root == "whitelist" && len(f) == 3 && playerName.MatchString(f[2]) && strings.EqualFold(f[1], "remove"):
		return RoleInvites, ActionWhitelistRemove, f[2]
	case serverCommands[root]:
		return RoleServer, ActionOther, ""
	}
	return RoleAdmin, ActionOther, ""
}
