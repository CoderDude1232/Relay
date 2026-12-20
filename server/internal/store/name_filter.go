package store

import "strings"

// Usernames that sexualise children or promote terrorism or violent
// extremism are refused like taken ones, so nobody learns which word was
// caught. The list is short on purpose: each part is matched anywhere in
// the name after normalizing (see normalizedName), so a common word here
// would block real people. Mirrored for profile names in the app
// (RelayKit NameFilter), which the relay never sees.
var blockedNameParts = []string{
	// Child sexual exploitation.
	"pedo", "paedo", "pedophil", "paedophil", "childporn", "childsex", "kidporn",
	"kiddieporn", "kiddyporn", "jailbait", "preteen", "pthc", "lolicon", "shotacon",
	"underagesex", "underagegirl", "underageboy", "underagenude", "teensex",
	"minorsex", "sellingcp", "buycp", "cpforsale", "cpseller", "cptrade",
	// Terrorism and violent extremism.
	"alqaeda", "alqaida", "islamicstate", "daesh", "jihadi", "heilhitler", "hitler",
	"siegheil", "whitepower", "whitegenocide", "racewar", "kukluxklan", "kkk",
	"atomwaffen", "neonazi", "naziparty", "schoolshooter", "massshooter",
}

// allowedNameParts are removed before matching: ordinary words that contain
// a blocked part ("torpedo", "stepped on" → "steppedon").
var allowedNameParts = []string{"torpedo", "pedometer", "pedolog", "ppedo"}

// BlockedUsername reports whether name contains a blocked part.
func BlockedUsername(name string) bool {
	n := normalizedName(name)
	for _, ok := range allowedNameParts {
		n = strings.ReplaceAll(n, ok, "")
	}
	for _, part := range blockedNameParts {
		if strings.Contains(n, part) {
			return true
		}
	}
	return false
}
