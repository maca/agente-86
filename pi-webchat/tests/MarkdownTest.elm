module MarkdownTest exposing (suite)

import Expect
import Html.Attributes as Attr
import PiWebchat.Markdown as Markdown
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector


suite : Test
suite =
    describe "Markdown"
        [ test "renders headings and paragraphs" <| \_ ->
            Markdown.toHtml "# Title\n\nSome **bold** text."
                |> Query.fromHtml
                |> Query.find [ Selector.tag "h1" ]
                |> Query.has [ Selector.text "Title" ]
        , test "renders lists" <| \_ ->
            Markdown.toHtml "- one\n- two"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "li" ]
                |> Query.count (Expect.equal 2)
        , test "renders tables" <| \_ ->
            Markdown.toHtml "| A | B |\n| - | - |\n| 1 | 2 |"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "th" ]
                |> Query.count (Expect.equal 2)
        , test "renders fenced code with the code class" <| \_ ->
            Markdown.toHtml "```js\nconst answer = 42;\n```"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "pre", Selector.class "code" ]
                |> Query.has [ Selector.tag "code" ]
        , test "highlights fenced code" <| \_ ->
            Markdown.toHtml "```js\nconst answer = 42;\n```"
                |> Query.fromHtml
                |> Query.findAll [ Selector.tag "span", Selector.class "hk" ]
                |> Query.count (Expect.equal 1)
        , test "renders inline code as escaped text" <| \_ ->
            Markdown.toHtml "Use `<tag>` here."
                |> Query.fromHtml
                |> Query.find [ Selector.tag "code" ]
                |> Query.has [ Selector.text "<tag>" ]
        , test "opens links safely in a new tab" <| \_ ->
            Markdown.toHtml "[site](https://example.com)"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "a" ]
                |> Query.has
                    [ Selector.attribute (Attr.target "_blank")
                    , Selector.attribute (Attr.rel "noopener")
                    , Selector.text "site"
                    ]
        , test "does not render raw HTML elements" <| \_ ->
            Markdown.toHtml "<script>alert('x')</script>\n\n**safe**"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "script" ]
        , test "keeps safe Markdown alongside raw HTML" <| \_ ->
            Markdown.toHtml "<span>raw</span>\n\n**safe**"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "strong" ]
                |> Query.has [ Selector.text "safe" ]
        , test "handles inline raw HTML without losing Markdown" <| \_ ->
            Markdown.toHtml "before <span>raw</span> after **safe**"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "strong" ]
                |> Query.has [ Selector.text "safe" ]
        , test "does not render inline raw HTML elements" <| \_ ->
            Markdown.toHtml "before <span>raw</span> after"
                |> Query.fromHtml
                |> Query.hasNot [ Selector.tag "span" ]
        , test "shared documents make javascript and data links inert" <| \_ ->
            Markdown.toSharedHtml "[script](javascript:alert(1)) and [data](data:text/html;base64,PHNjcmlwdD4=)"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.hasNot [ Selector.tag "a" ]
                    , Query.has [ Selector.text "script", Selector.text "data" ]
                    ]
        , test "shared documents omit remote images" <| \_ ->
            Markdown.toSharedHtml "![tracker](https://example.invalid/track.png)"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.hasNot [ Selector.tag "img" ]
                    , Query.has [ Selector.text "Image omitted: tracker" ]
                    ]
        , test "shared documents retain only explicit HTTP links with no referrer" <| \_ ->
            Markdown.toSharedHtml "[site](https://example.com)"
                |> Query.fromHtml
                |> Query.find [ Selector.tag "a" ]
                |> Query.has
                    [ Selector.attribute (Attr.rel "noopener noreferrer nofollow")
                    , Selector.attribute (Attr.target "_blank")
                    ]
        , test "shared documents still discard raw HTML" <| \_ ->
            Markdown.toSharedHtml "<script>alert('x')</script>\n\n**safe**"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.hasNot [ Selector.tag "script" ]
                    , Query.has [ Selector.tag "strong", Selector.text "safe" ]
                    ]
        , test "shared hostile links still leave a rendered heading and safe link" <| \_ ->
            Markdown.toSharedHtml "# Hostile\n\n[Safe](https://example.com/)\n\n[Bad](javascript:window.__fileScriptRuns++)\n\n[Data](data:text/html;base64,PHNjcmlwdD4=)\n\n![Remote](https://example.invalid/track.png)"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.has [ Selector.tag "h1", Selector.text "Hostile" ]
                    , Query.has [ Selector.tag "a" ]
                    , Query.has [ Selector.text "Image omitted: Remote" ]
                    ]
        , test "shared raw script with JavaScript operators still leaves rendered Markdown" <| \_ ->
            Markdown.toSharedHtml "# Hostile\n\n<script>window.__fileScriptRuns++</script>\n\n**safe**"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.has [ Selector.tag "h1", Selector.text "Hostile" ]
                    , Query.has [ Selector.tag "strong", Selector.text "safe" ]
                    , Query.hasNot [ Selector.tag "script" ]
                    , Query.hasNot [ Selector.text "__fileScriptRuns" ]
                    ]
        , test "shared raw void HTML falls back to inert source text" <| \_ ->
            Markdown.toSharedHtml "# Hostile\n\n<img src=\"https://example.invalid/raw-image.png\">\n\n**safe**"
                |> Query.fromHtml
                |> Expect.all
                    [ Query.has [ Selector.text "Hostile", Selector.text "safe" ]
                    , Query.hasNot [ Selector.tag "img" ]
                    ]
        ]
