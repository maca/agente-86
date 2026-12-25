module PiWebchat.Internal.Highlight exposing
    ( Language(..)
    , LineTokens
    , State
    , Token
    , TokenKind(..)
    , block
    , codeBlock
    , initialState
    , language
    , languageName
    , maxPlainSize
    , nextLine
    , plainLine
    , tokenText
    , tokenToHtml
    , tokenize
    , tokenizeLine
    )

{-| Deterministic, line-oriented syntax highlighting. Lexical state crosses
lines so diff old and new streams can be scanned independently.
-}

import Html exposing (Attribute, Html)
import Html.Attributes as Attr


maxPlainSize : Int
maxPlainSize =
    200 * 1024


type Language
    = Elm
    | Nix
    | Go
    | JavaScript
    | TypeScript
    | Python
    | Shell
    | Json
    | Yaml
    | Toml
    | HtmlLanguage
    | Css
    | Sql
    | Rust
    | MarkdownLanguage
    | CLike
    | Haskell
    | Lua


type TokenKind
    = PlainText
    | KeywordToken
    | StringToken
    | CommentToken
    | NumberToken
    | TypeToken


type alias Token =
    { kind : TokenKind
    , text : String
    }


type Mode
    = NormalMode
    | BlockCommentMode CommentState
    | DelimitedMode Delimiter
    | NixIndentedMode
    | HeredocMode Heredoc


type alias CommentState =
    { opening : String
    , closing : String
    , nested : Bool
    , depth : Int
    }


type alias Delimiter =
    { closing : String
    , escaped : Bool
    , multiline : Bool
    , doubled : Bool
    }


type alias Heredoc =
    { delimiter : String
    , stripTabs : Bool
    }


type alias State =
    { mode : Mode
    , pendingHeredoc : Maybe Heredoc
    , regexAllowed : Bool
    }


initialState : State
initialState =
    { mode = NormalMode
    , pendingHeredoc = Nothing
    , regexAllowed = True
    }


type alias LineTokens =
    { tokens : List Token
    , state : State
    }


block : String -> String -> Html msg
block name code =
    render [ Attr.class "highlight" ] name code


codeBlock : String -> String -> Html msg
codeBlock name code =
    render [ Attr.class "highlight code" ] name code


render : List (Attribute msg) -> String -> String -> Html msg
render attributes name code =
    case language name of
        Nothing ->
            Html.pre attributes [ Html.code [] [ Html.text code ] ]

        Just lang ->
            if String.length code > maxPlainSize then
                Html.pre attributes [ Html.code [] [ Html.text code ] ]

            else
                Html.pre attributes
                    [ Html.code [ Attr.attribute "data-language" (languageName lang) ]
                        (tokenize lang code |> List.map tokenToHtml)
                    ]


tokenToHtml : Token -> Html msg
tokenToHtml token =
    case token.kind of
        PlainText ->
            Html.text token.text

        KeywordToken ->
            highlightedSpan "hk" token.text

        StringToken ->
            highlightedSpan "hs" token.text

        CommentToken ->
            highlightedSpan "hc" token.text

        NumberToken ->
            highlightedSpan "hn" token.text

        TypeToken ->
            highlightedSpan "ht" token.text


highlightedSpan : String -> String -> Html msg
highlightedSpan className value =
    Html.span [ Attr.class className ] [ Html.text value ]


language : String -> Maybe Language
language name =
    let
        normalized =
            name
                |> String.trim
                |> String.toLower
                |> String.words
                |> List.head
                |> Maybe.withDefault ""
                |> stripLanguagePrefix
                |> pathExtension
    in
    languageAliases
        |> List.filterMap
            (\( alias, lang ) ->
                if alias == normalized then
                    Just lang

                else
                    Nothing
            )
        |> List.head


stripLanguagePrefix : String -> String
stripLanguagePrefix name =
    if String.startsWith "language-" name then
        String.dropLeft 9 name

    else
        name


pathExtension : String -> String
pathExtension name =
    if String.contains "/" name || String.contains "\\" name || String.contains "." name then
        name
            |> String.replace "\\" "/"
            |> String.split "/"
            |> List.reverse
            |> List.head
            |> Maybe.withDefault name
            |> String.split "."
            |> List.reverse
            |> List.head
            |> Maybe.withDefault name

    else
        name


languageName : Language -> String
languageName lang =
    case lang of
        Elm ->
            "elm"

        Nix ->
            "nix"

        Go ->
            "go"

        JavaScript ->
            "javascript"

        TypeScript ->
            "typescript"

        Python ->
            "python"

        Shell ->
            "shell"

        Json ->
            "json"

        Yaml ->
            "yaml"

        Toml ->
            "toml"

        HtmlLanguage ->
            "html"

        Css ->
            "css"

        Sql ->
            "sql"

        Rust ->
            "rust"

        MarkdownLanguage ->
            "markdown"

        CLike ->
            "c"

        Haskell ->
            "haskell"

        Lua ->
            "lua"


languageAliases : List ( String, Language )
languageAliases =
    [ ( "elm", Elm )
    , ( "nix", Nix )
    , ( "go", Go )
    , ( "golang", Go )
    , ( "js", JavaScript )
    , ( "jsx", JavaScript )
    , ( "javascript", JavaScript )
    , ( "mjs", JavaScript )
    , ( "cjs", JavaScript )
    , ( "ts", TypeScript )
    , ( "tsx", TypeScript )
    , ( "typescript", TypeScript )
    , ( "py", Python )
    , ( "py3", Python )
    , ( "python", Python )
    , ( "python3", Python )
    , ( "sh", Shell )
    , ( "bash", Shell )
    , ( "zsh", Shell )
    , ( "ksh", Shell )
    , ( "fish", Shell )
    , ( "shell", Shell )
    , ( "shellscript", Shell )
    , ( "json", Json )
    , ( "jsonc", Json )
    , ( "json5", Json )
    , ( "yaml", Yaml )
    , ( "yml", Yaml )
    , ( "toml", Toml )
    , ( "html", HtmlLanguage )
    , ( "htm", HtmlLanguage )
    , ( "xml", HtmlLanguage )
    , ( "css", Css )
    , ( "scss", Css )
    , ( "sass", Css )
    , ( "sql", Sql )
    , ( "mysql", Sql )
    , ( "postgres", Sql )
    , ( "postgresql", Sql )
    , ( "sqlite", Sql )
    , ( "rs", Rust )
    , ( "rust", Rust )
    , ( "md", MarkdownLanguage )
    , ( "markdown", MarkdownLanguage )
    , ( "mdown", MarkdownLanguage )
    , ( "mkd", MarkdownLanguage )
    , ( "c", CLike )
    , ( "h", CLike )
    , ( "cpp", CLike )
    , ( "c++", CLike )
    , ( "cc", CLike )
    , ( "cxx", CLike )
    , ( "java", CLike )
    , ( "c-like", CLike )
    , ( "hs", Haskell )
    , ( "haskell", Haskell )
    , ( "lua", Lua )
    ]


tokenText : List Token -> String
tokenText tokens =
    tokens |> List.map .text |> String.concat


tokenize : Language -> String -> List Token
tokenize lang code =
    if String.length code > maxPlainSize then
        [ Token PlainText code ]

    else
        tokenizeLines lang (String.split "\n" code) initialState []


tokenizeLines : Language -> List String -> State -> List Token -> List Token
tokenizeLines lang lines state reversedTokens =
    case lines of
        [] ->
            List.reverse reversedTokens

        line :: rest ->
            let
                result =
                    tokenizeLine lang state line

                withLine =
                    List.reverse result.tokens ++ reversedTokens
            in
            case rest of
                [] ->
                    List.reverse withLine

                _ ->
                    tokenizeLines lang rest (nextLine result.state) (Token PlainText "\n" :: withLine)


plainLine : String -> LineTokens
plainLine content =
    LineTokens [ Token PlainText content ] initialState


tokenizeLine : Language -> State -> String -> LineTokens
tokenizeLine lang state code =
    case state.mode of
        HeredocMode heredoc ->
            heredocLine lang state heredoc code

        _ ->
            scan lang state (String.toList code) [] [] Nothing


nextLine : State -> State
nextLine state =
    let
        afterString =
            case state.mode of
                DelimitedMode delimiter ->
                    if delimiter.multiline then
                        state

                    else
                        { state | mode = NormalMode }

                _ ->
                    state
    in
    case ( afterString.mode, afterString.pendingHeredoc ) of
        ( NormalMode, Just heredoc ) ->
            { afterString | mode = HeredocMode heredoc, pendingHeredoc = Nothing }

        _ ->
            afterString


{-| One scanning step. Steps are returned to the loop in `scan`, not called from
each other: a long line would otherwise overflow the stack.
-}
type Step
    = Next State (List Char) (List Char) (List Token) (Maybe Char)
    | Done LineTokens


scan : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> LineTokens
scan lang state chars plainReversed tokensReversed previousChar =
    case scanStep lang state chars plainReversed tokensReversed previousChar of
        Done result ->
            result

        Next nextState rest nextPlain nextTokens nextPrevious ->
            scan lang nextState rest nextPlain nextTokens nextPrevious


scanStep : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanStep lang state chars plainReversed tokensReversed previousChar =
    case chars of
        [] ->
            finish state plainReversed tokensReversed

        _ ->
            case state.mode of
                BlockCommentMode comment ->
                    continueBlockComment state chars plainReversed tokensReversed comment

                DelimitedMode delimiter ->
                    continueDelimited state chars plainReversed tokensReversed delimiter

                NixIndentedMode ->
                    continueNixIndented state chars plainReversed tokensReversed

                HeredocMode _ ->
                    finish state plainReversed tokensReversed

                NormalMode ->
                    scanNormal lang state chars plainReversed tokensReversed previousChar


finish : State -> List Char -> List Token -> Step
finish state plainReversed tokensReversed =
    Done (LineTokens (List.reverse (flushPlain plainReversed tokensReversed)) state)


scanNormal : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanNormal lang state chars plainReversed tokensReversed previousChar =
    case blockCommentStart lang chars of
        Just comment ->
            let
                ( value, rest, mode ) =
                    consumeBlockComment comment (String.toList comment.opening |> List.reverse) (dropPrefix comment.opening chars)
            in
            Next
                { state | mode = mode }
                rest
                []
                (Token CommentToken value :: flushPlain plainReversed tokensReversed)
                (lastChar value)

        Nothing ->
            case lineCommentStart lang previousChar chars of
                Just marker ->
                    let
                        ( value, rest ) =
                            consumeLineComment (String.toList marker |> List.reverse) (dropPrefix marker chars)
                    in
                    Next state rest [] (Token CommentToken value :: flushPlain plainReversed tokensReversed) (lastChar value)

                Nothing ->
                    scanOther lang state chars plainReversed tokensReversed previousChar


scanOther : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanOther lang state chars plainReversed tokensReversed previousChar =
    case ( lang, chars ) of
        ( Shell, '\\' :: escaped :: rest ) ->
            Next state rest (escaped :: '\\' :: plainReversed) tokensReversed (Just escaped)

        _ ->
            scanHeredocOrOther lang state chars plainReversed tokensReversed previousChar


scanHeredocOrOther : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanHeredocOrOther lang state chars plainReversed tokensReversed previousChar =
    case heredocStart lang previousChar chars of
        Just ( marker, heredoc, rest ) ->
            Next
                { state | pendingHeredoc = Just heredoc }
                rest
                []
                (Token StringToken marker :: flushPlain plainReversed tokensReversed)
                (lastChar marker)

        Nothing ->
            case rustCharStart lang chars of
                Just ( value, rest ) ->
                    Next
                        { state | regexAllowed = False }
                        rest
                        []
                        (Token StringToken value :: flushPlain plainReversed tokensReversed)
                        (lastChar value)

                Nothing ->
                    scanStringOrOther lang state chars plainReversed tokensReversed previousChar


scanStringOrOther : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanStringOrOther lang state chars plainReversed tokensReversed previousChar =
    case quoteStart lang previousChar chars of
        Just ( opening, delimiter, rest ) ->
            let
                ( value, remaining, mode ) =
                    consumeDelimited delimiter (String.toList opening |> List.reverse) rest
            in
            Next
                { state | mode = mode, regexAllowed = False }
                remaining
                []
                (Token StringToken value :: flushPlain plainReversed tokensReversed)
                (lastChar value)

        Nothing ->
            case nixIndentedStart lang chars of
                Just rest ->
                    let
                        ( value, remaining, mode ) =
                            consumeNixIndented [ '\'', '\'' ] rest
                    in
                    Next
                        { state | mode = mode }
                        remaining
                        []
                        (Token StringToken value :: flushPlain plainReversed tokensReversed)
                        (lastChar value)

                Nothing ->
                    scanRegexOrOther lang state chars plainReversed tokensReversed previousChar


scanRegexOrOther : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanRegexOrOther lang state chars plainReversed tokensReversed previousChar =
    case regexStart lang state previousChar chars of
        Just rest ->
            let
                ( value, remaining ) =
                    consumeRegex rest [ '/' ] False False
            in
            Next
                { state | regexAllowed = False }
                remaining
                []
                (Token StringToken value :: flushPlain plainReversed tokensReversed)
                (lastChar value)

        Nothing ->
            if numberStart chars then
                let
                    ( value, rest ) =
                        consumeNumber chars []
                in
                Next
                    { state | regexAllowed = False }
                    rest
                    []
                    (Token NumberToken value :: flushPlain plainReversed tokensReversed)
                    (lastChar value)

            else
                scanIdentifierOrPlain lang state chars plainReversed tokensReversed previousChar


scanIdentifierOrPlain : Language -> State -> List Char -> List Char -> List Token -> Maybe Char -> Step
scanIdentifierOrPlain lang state chars plainReversed tokensReversed previousChar =
    case chars of
        [] ->
            finish state plainReversed tokensReversed

        char :: rest ->
            if isIdentifierStart char then
                let
                    ( word, remaining ) =
                        consumeIdentifier lang chars []

                    kind =
                        classifyIdentifier lang word

                    nextRegexAllowed =
                        kind == KeywordToken && List.member word regexPrefixKeywords
                in
                Next
                    { state | regexAllowed = nextRegexAllowed }
                    remaining
                    []
                    (Token kind word :: flushPlain plainReversed tokensReversed)
                    (lastChar word)

            else
                Next
                    { state | regexAllowed = nextRegexAfterPlain state.regexAllowed char }
                    rest
                    (char :: plainReversed)
                    tokensReversed
                    (Just char)


flushPlain : List Char -> List Token -> List Token
flushPlain plainReversed tokensReversed =
    case plainReversed of
        [] ->
            tokensReversed

        _ ->
            Token PlainText (String.fromList (List.reverse plainReversed)) :: tokensReversed


continueBlockComment : State -> List Char -> List Char -> List Token -> CommentState -> Step
continueBlockComment state chars plainReversed tokensReversed comment =
    let
        ( value, rest, mode ) =
            consumeBlockComment comment [] chars
    in
    Next
        { state | mode = mode }
        rest
        []
        (Token CommentToken value :: flushPlain plainReversed tokensReversed)
        (lastChar value)


consumeBlockComment : CommentState -> List Char -> List Char -> ( String, List Char, Mode )
consumeBlockComment comment reversedText chars =
    if comment.nested && startsWith comment.opening chars then
        consumeBlockComment
            { comment | depth = comment.depth + 1 }
            (List.reverse (String.toList comment.opening) ++ reversedText)
            (dropPrefix comment.opening chars)

    else if startsWith comment.closing chars then
        let
            withClosing =
                List.reverse (String.toList comment.closing) ++ reversedText

            rest =
                dropPrefix comment.closing chars
        in
        if comment.depth == 1 then
            ( String.fromList (List.reverse withClosing), rest, NormalMode )

        else
            consumeBlockComment { comment | depth = comment.depth - 1 } withClosing rest

    else
        case chars of
            [] ->
                ( String.fromList (List.reverse reversedText), [], BlockCommentMode comment )

            char :: rest ->
                consumeBlockComment comment (char :: reversedText) rest


continueDelimited : State -> List Char -> List Char -> List Token -> Delimiter -> Step
continueDelimited state chars plainReversed tokensReversed delimiter =
    let
        ( value, rest, mode ) =
            consumeDelimited delimiter [] chars
    in
    Next
        { state | mode = mode, regexAllowed = False }
        rest
        []
        (Token StringToken value :: flushPlain plainReversed tokensReversed)
        (lastChar value)


consumeDelimited : Delimiter -> List Char -> List Char -> ( String, List Char, Mode )
consumeDelimited delimiter reversedText chars =
    let
        doubledClosing =
            delimiter.closing ++ delimiter.closing
    in
    if delimiter.doubled && startsWith doubledClosing chars then
        consumeDelimited delimiter
            (List.reverse (String.toList doubledClosing) ++ reversedText)
            (dropPrefix doubledClosing chars)

    else if startsWith delimiter.closing chars then
        ( String.fromList (List.reverse (List.reverse (String.toList delimiter.closing) ++ reversedText))
        , dropPrefix delimiter.closing chars
        , NormalMode
        )

    else
        case chars of
            [] ->
                ( String.fromList (List.reverse reversedText)
                , []
                , if delimiter.multiline then
                    DelimitedMode delimiter

                  else
                    NormalMode
                )

            '\\' :: rest ->
                if delimiter.escaped then
                    case rest of
                        [] ->
                            ( String.fromList (List.reverse ('\\' :: reversedText)), [], DelimitedMode delimiter )

                        char :: remaining ->
                            consumeDelimited delimiter (char :: '\\' :: reversedText) remaining

                else
                    consumeDelimited delimiter ('\\' :: reversedText) rest

            char :: rest ->
                consumeDelimited delimiter (char :: reversedText) rest


continueNixIndented : State -> List Char -> List Char -> List Token -> Step
continueNixIndented state chars plainReversed tokensReversed =
    let
        ( value, rest, mode ) =
            consumeNixIndented [] chars
    in
    Next
        { state | mode = mode }
        rest
        []
        (Token StringToken value :: flushPlain plainReversed tokensReversed)
        (lastChar value)


consumeNixIndented : List Char -> List Char -> ( String, List Char, Mode )
consumeNixIndented reversedText chars =
    if startsWith "''\\" chars then
        let
            escape =
                List.take 4 chars
        in
        consumeNixIndented (List.reverse escape ++ reversedText) (List.drop 4 chars)

    else if startsWith "''${" chars then
        consumeNixIndented (List.reverse (String.toList "''${") ++ reversedText) (dropPrefix "''${" chars)

    else if startsWith "'''" chars then
        consumeNixIndented (List.reverse (String.toList "'''") ++ reversedText) (dropPrefix "'''" chars)

    else if startsWith "''" chars then
        ( String.fromList (List.reverse (List.reverse [ '\'', '\'' ] ++ reversedText))
        , dropPrefix "''" chars
        , NormalMode
        )

    else
        case chars of
            [] ->
                ( String.fromList (List.reverse reversedText), [], NixIndentedMode )

            char :: rest ->
                consumeNixIndented (char :: reversedText) rest


blockCommentStart : Language -> List Char -> Maybe CommentState
blockCommentStart lang chars =
    let
        delimiter =
            case lang of
                Elm ->
                    Just ( "{-", "-}", True )

                Haskell ->
                    Just ( "{-", "-}", True )

                HtmlLanguage ->
                    Just ( "<!--", "-->", False )

                MarkdownLanguage ->
                    Just ( "<!--", "-->", False )

                Css ->
                    Just ( "/*", "*/", False )

                Nix ->
                    Just ( "/*", "*/", False )

                Sql ->
                    Just ( "/*", "*/", False )

                Lua ->
                    Just ( "--[[", "]]", False )

                Python ->
                    Nothing

                Shell ->
                    Nothing

                Json ->
                    Nothing

                Yaml ->
                    Nothing

                Toml ->
                    Nothing

                _ ->
                    Just ( "/*", "*/", False )
    in
    delimiter
        |> Maybe.andThen
            (\( opening, closing, nested ) ->
                if startsWith opening chars then
                    Just (CommentState opening closing nested 1)

                else
                    Nothing
            )


lineCommentStart : Language -> Maybe Char -> List Char -> Maybe String
lineCommentStart lang previousChar chars =
    let
        markers =
            case lang of
                Elm ->
                    [ "--" ]

                Haskell ->
                    [ "--" ]

                Nix ->
                    [ "#" ]

                Python ->
                    [ "#" ]

                Shell ->
                    [ "#" ]

                Yaml ->
                    [ "#" ]

                Toml ->
                    [ "#" ]

                Sql ->
                    [ "--" ]

                Lua ->
                    [ "--" ]

                Go ->
                    [ "//" ]

                JavaScript ->
                    [ "//" ]

                TypeScript ->
                    [ "//" ]

                Rust ->
                    [ "//" ]

                CLike ->
                    [ "//" ]

                Json ->
                    []

                HtmlLanguage ->
                    []

                Css ->
                    []

                MarkdownLanguage ->
                    []

        hashNeedsBoundary =
            (lang == Shell || lang == Yaml)
                && not (commentHashBoundary previousChar)
    in
    markers
        |> List.filter
            (\marker ->
                startsWith marker chars && not (hashNeedsBoundary && marker == "#")
            )
        |> List.head


commentHashBoundary : Maybe Char -> Bool
commentHashBoundary previousChar =
    case previousChar of
        Nothing ->
            True

        Just char ->
            char == ' ' || char == '\t' || char == '\u{000D}' || char == ';' || char == '(' || char == ')' || char == '|' || char == '&'


consumeLineComment : List Char -> List Char -> ( String, List Char )
consumeLineComment reversedText chars =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if char == '\u{000D}' then
                ( String.fromList (List.reverse reversedText), chars )

            else
                consumeLineComment (char :: reversedText) rest


{-| An apostrophe inside YAML or HTML prose is not a quote.
-}
quoteStart : Language -> Maybe Char -> List Char -> Maybe ( String, Delimiter, List Char )
quoteStart lang previousChar chars =
    let
        opensAfter allowed =
            case previousChar of
                Nothing ->
                    lang == Yaml

                Just char ->
                    String.contains (String.fromChar char) allowed
    in
    if (lang == Yaml && not (opensAfter " \t[{,:!")) || (lang == HtmlLanguage && not (opensAfter "= \t")) then
        Nothing

    else
        stringStart lang chars


stringStart : Language -> List Char -> Maybe ( String, Delimiter, List Char )
stringStart lang chars =
    case lang of
        Python ->
            pythonStringStart chars

        Rust ->
            rustStringStart chars

        Nix ->
            quotedString "\"" True True False chars

        Go ->
            firstString
                [ quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                , quotedString "`" False True False chars
                ]

        JavaScript ->
            scriptString chars

        TypeScript ->
            scriptString chars

        Shell ->
            firstString
                [ quotedString "\"" True True False chars
                , quotedString "'" False True False chars
                , quotedString "`" True True False chars
                ]

        Json ->
            quotedString "\"" True False False chars

        Yaml ->
            firstString
                [ quotedString "\"" True True False chars
                , quotedString "'" False True True chars
                ]

        Toml ->
            firstString
                [ quotedString "\"\"\"" True True False chars
                , quotedString "'''" False True False chars
                , quotedString "\"" True False False chars
                , quotedString "'" False False False chars
                ]

        Sql ->
            firstString
                [ quotedString "'" False True True chars
                , quotedString "\"" False True True chars
                , quotedString "`" True True False chars
                ]

        Elm ->
            firstString
                [ quotedString "\"\"\"" True True False chars
                , quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                ]

        MarkdownLanguage ->
            markdownCodeStart chars

        HtmlLanguage ->
            firstString
                [ quotedString "\"" False False False chars
                , quotedString "'" False False False chars
                ]

        Css ->
            firstString
                [ quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                ]

        Haskell ->
            firstString
                [ quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                ]

        Lua ->
            firstString
                [ quotedString "[[" False True False chars
                , quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                ]

        CLike ->
            firstString
                [ quotedString "\"" True False False chars
                , quotedString "'" True False False chars
                ]


quotedString : String -> Bool -> Bool -> Bool -> List Char -> Maybe ( String, Delimiter, List Char )
quotedString opening escaped multiline doubled chars =
    if startsWith opening chars then
        Just ( opening, Delimiter opening escaped multiline doubled, dropPrefix opening chars )

    else
        Nothing


firstString : List (Maybe a) -> Maybe a
firstString options =
    case options of
        [] ->
            Nothing

        option :: rest ->
            case option of
                Just _ ->
                    option

                Nothing ->
                    firstString rest


scriptString : List Char -> Maybe ( String, Delimiter, List Char )
scriptString chars =
    firstString
        [ quotedString "\"" True False False chars
        , quotedString "'" True False False chars
        , quotedString "`" True True False chars
        ]


pythonStringStart : List Char -> Maybe ( String, Delimiter, List Char )
pythonStringStart chars =
    let
        prefixes =
            [ "", "r", "u", "b", "f", "br", "rb", "fr", "rf" ]

        tryPrefix prefix =
            let
                actualPrefix =
                    chars |> List.take (String.length prefix) |> String.fromList
            in
            if String.toLower actualPrefix /= prefix then
                Nothing

            else
                firstString
                    [ quotedString (actualPrefix ++ "\"\"\"") True True False chars
                    , quotedString (actualPrefix ++ "'''") True True False chars
                    , quotedString (actualPrefix ++ "\"") True False False chars
                    , quotedString (actualPrefix ++ "'") True False False chars
                    ]
                    |> Maybe.map (\( opening, delimiter, rest ) -> ( opening, { delimiter | closing = String.dropLeft (String.length actualPrefix) delimiter.closing }, rest ))
    in
    prefixes |> List.filterMap tryPrefix |> List.head


rustStringStart : List Char -> Maybe ( String, Delimiter, List Char )
rustStringStart chars =
    case rustRawStart chars of
        Just result ->
            Just result

        Nothing ->
            firstString
                [ rustByteString chars
                , quotedString "\"" True True False chars
                ]


rustByteString : List Char -> Maybe ( String, Delimiter, List Char )
rustByteString chars =
    case chars of
        'b' :: rest ->
            quotedString "\"" True True False rest
                |> Maybe.map (\( opening, delimiter, remaining ) -> ( "b" ++ opening, delimiter, remaining ))

        _ ->
            Nothing


rustRawStart : List Char -> Maybe ( String, Delimiter, List Char )
rustRawStart chars =
    let
        ( prefix, afterPrefix ) =
            case chars of
                'b' :: 'r' :: rest ->
                    ( "br", rest )

                'r' :: rest ->
                    ( "r", rest )

                _ ->
                    ( "", [] )

        ( hashes, afterHashes ) =
            span ((==) '#') afterPrefix
    in
    case ( prefix, afterHashes ) of
        ( "", _ ) ->
            Nothing

        ( _, '"' :: rest ) ->
            let
                hashText =
                    String.fromList hashes

                opening =
                    prefix ++ hashText ++ "\""
            in
            Just ( opening, Delimiter ("\"" ++ hashText) False True False, rest )

        _ ->
            Nothing


rustCharStart : Language -> List Char -> Maybe ( String, List Char )
rustCharStart lang chars =
    if lang /= Rust then
        Nothing

    else
        case chars of
            '\'' :: '\\' :: escaped :: '\'' :: rest ->
                Just ( String.fromList [ '\'', '\\', escaped, '\'' ], rest )

            '\'' :: char :: '\'' :: rest ->
                if char == '\\' then
                    Nothing

                else
                    Just ( String.fromList [ '\'', char, '\'' ], rest )

            _ ->
                Nothing


markdownCodeStart : List Char -> Maybe ( String, Delimiter, List Char )
markdownCodeStart chars =
    let
        ( ticks, rest ) =
            span ((==) '`') chars
    in
    case ticks of
        [] ->
            Nothing

        _ ->
            let
                opening =
                    String.fromList ticks
            in
            Just ( opening, Delimiter opening False False False, rest )


nixIndentedStart : Language -> List Char -> Maybe (List Char)
nixIndentedStart lang chars =
    if lang == Nix && startsWith "''" chars then
        Just (List.drop 2 chars)

    else
        Nothing


regexStart : Language -> State -> Maybe Char -> List Char -> Maybe (List Char)
regexStart lang state previousChar chars =
    if (lang == JavaScript || lang == TypeScript) && state.regexAllowed && previousChar /= Just '<' then
        case chars of
            '/' :: next :: rest ->
                if next == '/' || next == '*' || next == '=' || next == ' ' || next == '\t' then
                    Nothing

                else
                    Just (next :: rest)

            _ ->
                Nothing

    else
        Nothing


consumeRegex : List Char -> List Char -> Bool -> Bool -> ( String, List Char )
consumeRegex chars reversedText inClass escaped =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if escaped then
                consumeRegex rest (char :: reversedText) inClass False

            else if char == '\\' then
                consumeRegex rest (char :: reversedText) inClass True

            else if char == '[' then
                consumeRegex rest (char :: reversedText) True False

            else if char == ']' then
                consumeRegex rest (char :: reversedText) False False

            else if char == '/' && not inClass then
                let
                    ( flags, remaining ) =
                        span Char.isAlpha rest
                in
                ( String.fromList (List.reverse (List.reverse flags ++ (char :: reversedText))), remaining )

            else
                consumeRegex rest (char :: reversedText) inClass False


heredocStart : Language -> Maybe Char -> List Char -> Maybe ( String, Heredoc, List Char )
heredocStart lang previousChar chars =
    if lang /= Shell || previousChar == Just '<' then
        Nothing

    else
        case chars of
            '<' :: '<' :: rest ->
                parseHeredocMarker rest False

            _ ->
                Nothing


parseHeredocMarker : List Char -> Bool -> Maybe ( String, Heredoc, List Char )
parseHeredocMarker chars stripTabs =
    case chars of
        '-' :: rest ->
            if not stripTabs then
                parseHeredocMarker rest True

            else
                Nothing

        _ ->
            let
                ( spaces, afterSpaces ) =
                    span (\char -> char == ' ' || char == '\t') chars

                opening =
                    (if stripTabs then
                        "<<-"

                     else
                        "<<"
                    )
                        ++ String.fromList spaces
            in
            case afterSpaces of
                quote :: rest ->
                    if quote == '\'' || quote == '"' then
                        let
                            ( delimiter, remaining ) =
                                span ((/=) quote) rest
                        in
                        case ( delimiter, remaining ) of
                            ( _ :: _, _ :: afterDelimiter ) ->
                                heredocResult (opening ++ String.fromList (quote :: delimiter ++ [ quote ])) afterDelimiter (String.fromList delimiter) stripTabs

                            _ ->
                                Nothing

                    else
                        let
                            ( delimiter, remaining ) =
                                span isHeredocDelimiterChar afterSpaces
                        in
                        case delimiter of
                            [] ->
                                Nothing

                            first :: _ ->
                                -- A digit is a shift count, as in $((1 << 2)).
                                if Char.isDigit first then
                                    Nothing

                                else
                                    heredocResult (opening ++ String.fromList delimiter) remaining (String.fromList delimiter) stripTabs

                [] ->
                    Nothing


heredocResult : String -> List Char -> String -> Bool -> Maybe ( String, Heredoc, List Char )
heredocResult marker rest delimiter stripTabs =
    Just ( marker, Heredoc delimiter stripTabs, rest )


isHeredocDelimiterChar : Char -> Bool
isHeredocDelimiterChar char =
    Char.isAlphaNum char || char == '_' || char == '-' || char == '.'


heredocLine : Language -> State -> Heredoc -> String -> LineTokens
heredocLine lang state heredoc code =
    let
        candidate =
            if heredoc.stripTabs then
                String.dropLeft (List.length (takeWhile ((==) '\t') (String.toList code))) code

            else
                code
    in
    if candidate == heredoc.delimiter then
        LineTokens [ Token StringToken code ] { state | mode = NormalMode, regexAllowed = True }

    else
        LineTokens [ Token StringToken code ] state


numberStart : List Char -> Bool
numberStart chars =
    case chars of
        char :: rest ->
            Char.isDigit char
                || (char
                        == '.'
                        && (case rest of
                                next :: _ ->
                                    Char.isDigit next

                                [] ->
                                    False
                           )
                   )

        [] ->
            False


consumeNumber : List Char -> List Char -> ( String, List Char )
consumeNumber chars reversedText =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if Char.isAlphaNum char || char == '_' || char == '.' then
                consumeNumber rest (char :: reversedText)

            else if (char == '+' || char == '-') && followsExponent reversedText then
                consumeNumber rest (char :: reversedText)

            else
                ( String.fromList (List.reverse reversedText), chars )


followsExponent : List Char -> Bool
followsExponent reversedText =
    case reversedText of
        char :: _ ->
            char == 'e' || char == 'E' || char == 'p' || char == 'P'

        [] ->
            False


isIdentifierStart : Char -> Bool
isIdentifierStart char =
    Char.isAlpha char || char == '_' || char == '$'


isIdentifierChar : Language -> Char -> Bool
isIdentifierChar lang char =
    Char.isAlphaNum char
        || char
        == '_'
        || char
        == '$'
        || char
        == '?'
        || char
        == '!'
        || ((lang == Css || lang == HtmlLanguage) && char == '-')


consumeIdentifier : Language -> List Char -> List Char -> ( String, List Char )
consumeIdentifier lang chars reversedText =
    case chars of
        [] ->
            ( String.fromList (List.reverse reversedText), [] )

        char :: rest ->
            if isIdentifierChar lang char then
                consumeIdentifier lang rest (char :: reversedText)

            else
                ( String.fromList (List.reverse reversedText), chars )


classifyIdentifier : Language -> String -> TokenKind
classifyIdentifier lang word =
    if isKeyword lang word then
        KeywordToken

    else if isType lang word then
        TypeToken

    else
        PlainText


isKeyword : Language -> String -> Bool
isKeyword lang word =
    List.member word (keywords lang)
        || (caseInsensitive lang && List.member (String.toLower word) (keywords lang))


isType : Language -> String -> Bool
isType lang word =
    List.member word (types lang)
        || (caseInsensitive lang && List.member (String.toLower word) (types lang))
        || ((lang == Elm || lang == Haskell)
                && (String.uncons word
                        |> Maybe.map (Tuple.first >> Char.isUpper)
                        |> Maybe.withDefault False
                   )
           )


caseInsensitive : Language -> Bool
caseInsensitive lang =
    lang == Sql || lang == HtmlLanguage || lang == Css


nextRegexAfterPlain : Bool -> Char -> Bool
nextRegexAfterPlain previous char =
    if char == ' ' || char == '\t' || char == '\u{000D}' then
        previous

    else
        not (char == ')' || char == ']' || char == '}' || char == '+' || char == '-')


regexPrefixKeywords : List String
regexPrefixKeywords =
    [ "await", "case", "delete", "do", "else", "in", "instanceof", "of", "return", "throw", "typeof", "void", "yield" ]


keywords : Language -> List String
keywords lang =
    case lang of
        Elm ->
            [ "alias", "as", "case", "else", "exposing", "if", "import", "in", "infix", "infixl", "infixr", "let", "module", "of", "port", "then", "type" ]

        Haskell ->
            [ "as", "case", "class", "data", "default", "deriving", "do", "else", "foreign", "if", "import", "in", "infix", "infixl", "infixr", "instance", "let", "module", "newtype", "of", "then", "type", "where" ]

        Nix ->
            [ "assert", "else", "if", "inherit", "let", "or", "rec", "then", "with" ]

        Go ->
            [ "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "in", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var" ]

        JavaScript ->
            scriptKeywords

        TypeScript ->
            scriptKeywords ++ [ "abstract", "declare", "enum", "implements", "interface", "keyof", "namespace", "private", "protected", "public", "readonly", "satisfies", "type" ]

        Python ->
            [ "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield" ]

        Shell ->
            [ "case", "coproc", "do", "done", "elif", "else", "esac", "fi", "for", "function", "if", "in", "select", "then", "time", "until", "while" ]

        Json ->
            [ "false", "null", "true" ]

        Yaml ->
            [ "false", "null", "true" ]

        Toml ->
            [ "false", "true" ]

        Sql ->
            [ "add", "all", "alter", "and", "as", "begin", "by", "case", "commit", "create", "delete", "distinct", "drop", "else", "end", "foreign", "from", "full", "group", "having", "in", "index", "inner", "insert", "into", "is", "join", "left", "like", "limit", "not", "null", "offset", "on", "or", "order", "outer", "primary", "references", "return", "right", "rollback", "select", "set", "table", "transaction", "union", "update", "values", "view", "when", "where" ]

        Rust ->
            [ "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while" ]

        Css ->
            [ "charset", "import", "inherit", "initial", "keyframes", "media", "namespace", "revert", "supports", "unset" ]

        HtmlLanguage ->
            [ "doctype" ]

        Lua ->
            [ "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while" ]

        CLike ->
            [ "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "import", "in", "instanceof", "let", "new", "null", "package", "private", "protected", "public", "return", "static", "struct", "switch", "this", "throw", "true", "try", "typedef", "union", "var", "while" ]

        MarkdownLanguage ->
            []


scriptKeywords : List String
scriptKeywords =
    [ "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do", "else", "export", "extends", "false", "finally", "for", "from", "function", "get", "if", "import", "in", "instanceof", "let", "new", "null", "of", "return", "set", "static", "super", "switch", "this", "throw", "true", "try", "typeof", "undefined", "var", "void", "while", "with", "yield" ]


types : Language -> List String
types lang =
    case lang of
        Elm ->
            []

        Haskell ->
            []

        Nix ->
            [ "attrs", "bool", "float", "int", "list", "path", "set", "string" ]

        Go ->
            [ "any", "bool", "byte", "complex128", "complex64", "error", "float32", "float64", "int", "int16", "int32", "int64", "int8", "rune", "string", "uint", "uint16", "uint32", "uint64", "uint8", "uintptr" ]

        JavaScript ->
            [ "Array", "Boolean", "Map", "Number", "Object", "Promise", "RegExp", "Set", "String", "Symbol" ]

        TypeScript ->
            [ "Array", "Boolean", "Map", "Number", "Object", "Promise", "RegExp", "Set", "String", "Symbol", "any", "bigint", "boolean", "never", "number", "object", "string", "unknown", "void" ]

        Python ->
            [ "bool", "bytes", "complex", "dict", "float", "frozenset", "int", "list", "object", "set", "str", "tuple", "type" ]

        Shell ->
            []

        Json ->
            []

        Yaml ->
            []

        Toml ->
            []

        Sql ->
            [ "blob", "bool", "boolean", "char", "date", "decimal", "double", "float", "int", "integer", "json", "numeric", "real", "text", "time", "timestamp", "varchar" ]

        Rust ->
            [ "bool", "char", "f32", "f64", "i128", "i16", "i32", "i64", "i8", "isize", "str", "u128", "u16", "u32", "u64", "u8", "usize" ]

        Css ->
            [ "absolute", "auto", "background", "block", "border", "color", "display", "flex", "font", "grid", "height", "inline", "margin", "none", "padding", "position", "relative", "static", "width" ]

        HtmlLanguage ->
            [ "a", "body", "button", "code", "div", "h1", "h2", "h3", "head", "html", "li", "ol", "p", "pre", "script", "span", "style", "table", "tbody", "td", "th", "thead", "tr", "ul" ]

        Lua ->
            [ "boolean", "function", "number", "string", "table", "thread", "userdata" ]

        CLike ->
            [ "bool", "boolean", "char", "const", "double", "float", "int", "long", "short", "signed", "size_t", "uint8_t", "unsigned", "void" ]

        MarkdownLanguage ->
            []


startsWith : String -> List Char -> Bool
startsWith prefix chars =
    stripPrefix (String.toList prefix) chars /= Nothing


dropPrefix : String -> List Char -> List Char
dropPrefix prefix chars =
    stripPrefix (String.toList prefix) chars |> Maybe.withDefault chars


stripPrefix : List Char -> List Char -> Maybe (List Char)
stripPrefix prefix chars =
    case ( prefix, chars ) of
        ( [], rest ) ->
            Just rest

        ( expected :: expectedRest, actual :: actualRest ) ->
            if expected == actual then
                stripPrefix expectedRest actualRest

            else
                Nothing

        _ ->
            Nothing


span : (a -> Bool) -> List a -> ( List a, List a )
span predicate items =
    spanHelp predicate items []


spanHelp : (a -> Bool) -> List a -> List a -> ( List a, List a )
spanHelp predicate items reversed =
    case items of
        [] ->
            ( List.reverse reversed, [] )

        item :: rest ->
            if predicate item then
                spanHelp predicate rest (item :: reversed)

            else
                ( List.reverse reversed, items )


takeWhile : (a -> Bool) -> List a -> List a
takeWhile predicate items =
    span predicate items |> Tuple.first


lastChar : String -> Maybe Char
lastChar value =
    value |> String.toList |> List.reverse |> List.head
