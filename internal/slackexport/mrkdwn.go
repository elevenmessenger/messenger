package slackexport

import (
	"regexp"
	"strings"
)

// TranslateMrkdwn turns Slack's message markup into the plain text Eleven
// renders: <@U…> mentions become @Name, <#C…|general> becomes #general,
// <url|label> becomes "label (url)", <!here>/<!channel> become literal @here /
// @channel text (never anything a future mention system would trigger), and
// the &lt; &gt; &amp; entities Slack escapes are unescaped LAST, so text that
// merely talks about tags never parses as one.
func TranslateMrkdwn(text string, userNames, channelNames map[string]string) string {
	out := tagRe.ReplaceAllStringFunc(text, func(tag string) string {
		body := tag[1 : len(tag)-1]
		content, label, hasLabel := strings.Cut(body, "|")
		switch {
		case strings.HasPrefix(content, "@"):
			if hasLabel && label != "" {
				return "@" + label
			}
			if name := userNames[content[1:]]; name != "" {
				return "@" + name
			}
			return "@" + content[1:]
		case strings.HasPrefix(content, "#"):
			if hasLabel && label != "" {
				return "#" + label
			}
			if name := channelNames[content[1:]]; name != "" {
				return "#" + name
			}
			return "#" + content[1:]
		case strings.HasPrefix(content, "!"):
			cmd := content[1:]
			switch {
			case cmd == "here" || cmd == "channel" || cmd == "everyone":
				return "@" + cmd
			case strings.HasPrefix(cmd, "date"):
				// <!date^epoch^format|fallback> — the fallback is the readable form.
				if hasLabel {
					return label
				}
				return ""
			default:
				if hasLabel {
					return label
				}
				return ""
			}
		default: // a link: <url> or <url|label>
			if hasLabel && label != "" && label != content {
				return label + " (" + content + ")"
			}
			return content
		}
	})
	out = strings.ReplaceAll(out, "&lt;", "<")
	out = strings.ReplaceAll(out, "&gt;", ">")
	out = strings.ReplaceAll(out, "&amp;", "&")
	return out
}

// tagRe matches one <…> mrkdwn tag. Slack escapes literal angle brackets as
// entities, so every raw <…> in an export is a tag.
var tagRe = regexp.MustCompile(`<[^<>]+>`)
