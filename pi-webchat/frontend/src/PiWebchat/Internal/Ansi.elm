module PiWebchat.Internal.Ansi exposing
    ( toHtml
    )

{-| ANSI escape-sequence rendering.

# Render

@docs toHtml

-}

import Html exposing (Html, Attribute)
import Html.Attributes as Attr


{-| Render ANSI SGR styling as escaped HTML inside a preformatted block.
-}
toHtml : String -> Html msg
toHtml input =
    Html.pre [ Attr.class "ansi" ]
        (input
            |> String.replace "\r\n" "\n"
            |> parseSegments
            |> List.map segmentToHtml
        )


type alias Style =
    { bold : Bool
    , dim : Bool
    , italic : Bool
    , underline : Bool
    , foreground : Maybe String
    , background : Maybe String
    }


type alias Segment =
    { style : Style
    , text : String
    }


type ColorTarget
    = Foreground
    | Background


emptyStyle : Style
emptyStyle =
    { bold = False
    , dim = False
    , italic = False
    , underline = False
    , foreground = Nothing
    , background = Nothing
    }


parseSegments : String -> List Segment
parseSegments input =
    parse emptyStyle (String.toList input) [] []


parse : Style -> List Char -> List Char -> List Segment -> List Segment
parse style chars textReversed segmentsReversed =
    case chars of
        [] ->
            List.reverse (flushSegment style textReversed segmentsReversed)

        '\u{001B}' :: '[' :: rest ->
            handleCsi style rest textReversed segmentsReversed

        '\u{001B}' :: ']' :: rest ->
            parse style (consumeOsc rest) textReversed segmentsReversed

        '\u{009B}' :: rest ->
            handleCsi style rest textReversed segmentsReversed

        '\u{009D}' :: rest ->
            parse style (consumeOsc rest) textReversed segmentsReversed

        '\u{001B}' :: code :: rest ->
            if code == 'P' || code == 'X' || code == '^' || code == '_' then
                parse style (consumeSt rest) textReversed segmentsReversed

            else if code == '(' || code == ')' || code == '*' || code == '+' then
                case rest of
                    _ :: remaining ->
                        parse style remaining textReversed segmentsReversed

                    [] ->
                        parse style [] textReversed segmentsReversed

            else
                parse style rest textReversed segmentsReversed

        '\u{001B}' :: [] ->
            parse style [] textReversed segmentsReversed

        char :: rest ->
            parse style rest (char :: textReversed) segmentsReversed


handleCsi : Style -> List Char -> List Char -> List Segment -> List Segment
handleCsi style rest textReversed segmentsReversed =
    let
        ( final, params, remaining ) =
            consumeCsi rest []
    in
    case final of
        Just 'm' ->
            parse (applySgr params style) remaining [] (flushSegment style textReversed segmentsReversed)

        _ ->
            parse style remaining textReversed segmentsReversed


consumeCsi : List Char -> List Char -> ( Maybe Char, String, List Char )
consumeCsi chars reversedParams =
    case chars of
        [] ->
            ( Nothing, String.fromList (List.reverse reversedParams), [] )

        char :: rest ->
            if char == '\n' || char == '\r' || char == '\u{001B}' then
                ( Nothing, String.fromList (List.reverse reversedParams), chars )

            else if char >= '@' && char <= '~' then
                ( Just char, String.fromList (List.reverse reversedParams), rest )

            else if char >= ' ' && char <= '~' then
                consumeCsi rest (char :: reversedParams)

            else
                ( Nothing, String.fromList (List.reverse reversedParams), chars )


consumeOsc : List Char -> List Char
consumeOsc chars =
    case chars of
        [] ->
            []

        '\u{0007}' :: rest ->
            rest

        '\u{001B}' :: '\\' :: rest ->
            rest

        '\u{009C}' :: rest ->
            rest

        _ :: rest ->
            consumeOsc rest


consumeSt : List Char -> List Char
consumeSt chars =
    case chars of
        [] ->
            []

        '\u{001B}' :: '\\' :: rest ->
            rest

        '\u{009C}' :: rest ->
            rest

        _ :: rest ->
            consumeSt rest


flushSegment : Style -> List Char -> List Segment -> List Segment
flushSegment style textReversed segmentsReversed =
    case textReversed of
        [] ->
            segmentsReversed

        _ ->
            { style = style
            , text = String.fromList (List.reverse textReversed)
            }
                :: segmentsReversed


segmentToHtml : Segment -> Html msg
segmentToHtml segment =
    case styleAttributes segment.style of
        [] ->
            Html.text segment.text

        attributes ->
            Html.span attributes [ Html.text segment.text ]


styleAttributes : Style -> List (Attribute msg)
styleAttributes style =
    List.concat
        [ if style.bold then
            [ Attr.style "font-weight" "bold" ]

          else
            []
        , if style.dim then
            [ Attr.style "opacity" "0.5" ]

          else
            []
        , if style.italic then
            [ Attr.style "font-style" "italic" ]

          else
            []
        , if style.underline then
            [ Attr.style "text-decoration" "underline" ]

          else
            []
        , case style.foreground of
            Just color ->
                [ Attr.style "color" color ]

            Nothing ->
                []
        , case style.background of
            Just color ->
                [ Attr.style "background-color" color ]

            Nothing ->
                []
        ]


applySgr : String -> Style -> Style
applySgr params style =
    case parseParams params of
        Just codes ->
            applyCodes codes style

        Nothing ->
            style


parseParams : String -> Maybe (List Int)
parseParams params =
    if String.isEmpty params then
        Just [ 0 ]

    else
        parseParamList (String.split ";" params) []


parseParamList : List String -> List Int -> Maybe (List Int)
parseParamList parts reversedParams =
    case parts of
        [] ->
            Just (List.reverse reversedParams)

        part :: rest ->
            if String.isEmpty part then
                parseParamList rest (0 :: reversedParams)

            else
                case String.toInt part of
                    Just value ->
                        parseParamList rest (value :: reversedParams)

                    Nothing ->
                        Nothing


applyCodes : List Int -> Style -> Style
applyCodes codes style =
    case codes of
        [] ->
            style

        code :: rest ->
            case code of
                0 ->
                    applyCodes rest emptyStyle

                1 ->
                    applyCodes rest { style | bold = True }

                2 ->
                    applyCodes rest { style | dim = True }

                3 ->
                    applyCodes rest { style | italic = True }

                4 ->
                    applyCodes rest { style | underline = True }

                22 ->
                    applyCodes rest { style | bold = False, dim = False }

                23 ->
                    applyCodes rest { style | italic = False }

                24 ->
                    applyCodes rest { style | underline = False }

                39 ->
                    applyCodes rest { style | foreground = Nothing }

                49 ->
                    applyCodes rest { style | background = Nothing }

                38 ->
                    applyExtended Foreground rest style

                48 ->
                    applyExtended Background rest style

                _ ->
                    applyOtherCode code rest style


applyExtended : ColorTarget -> List Int -> Style -> Style
applyExtended target args style =
    case args of
        5 :: value :: remaining ->
            applyCodes remaining (setColor target (paletteColor (clamp 0 255 value)) style)

        2 :: red :: green :: blue :: remaining ->
            applyCodes remaining
                (setColor target
                    (rgbCss
                        (clamp 0 255 red)
                        (clamp 0 255 green)
                        (clamp 0 255 blue)
                    )
                    style
                )

        _ ->
            style


setColor : ColorTarget -> String -> Style -> Style
setColor target color style =
    case target of
        Foreground ->
            { style | foreground = Just color }

        Background ->
            { style | background = Just color }


applyOtherCode : Int -> List Int -> Style -> Style
applyOtherCode code rest style =
    if code >= 30 && code <= 37 then
        applyCodes rest { style | foreground = Just (paletteColor (code - 30)) }

    else if code >= 90 && code <= 97 then
        applyCodes rest { style | foreground = Just (paletteColor (code - 90 + 8)) }

    else if code >= 40 && code <= 47 then
        applyCodes rest { style | background = Just (paletteColor (code - 40)) }

    else if code >= 100 && code <= 107 then
        applyCodes rest { style | background = Just (paletteColor (code - 100 + 8)) }

    else
        applyCodes rest style


{-| The 16 base colours defer to the stylesheet's `--ansi-N`, so they follow the theme.
-}
paletteColor : Int -> String
paletteColor value =
    if value < 16 then
        ansiPalette
            |> List.drop value
            |> List.head
            |> Maybe.map (\( red, green, blue ) -> rgbCss red green blue)
            |> Maybe.withDefault (rgbCss 0 0 0)
            |> themed value

    else if value < 232 then
        let
            index =
                value - 16

            red =
                cubeLevel (index // 36)

            green =
                cubeLevel (modBy 6 (index // 6))

            blue =
                cubeLevel (modBy 6 index)
        in
        rgbCss red green blue

    else
        let
            gray =
                8 + (value - 232) * 10
        in
        rgbCss gray gray gray


ansiPalette : List ( Int, Int, Int )
ansiPalette =
    [ ( 0, 0, 0 )
    , ( 205, 0, 0 )
    , ( 0, 205, 0 )
    , ( 205, 205, 0 )
    , ( 0, 0, 238 )
    , ( 205, 0, 205 )
    , ( 0, 205, 205 )
    , ( 229, 229, 229 )
    , ( 127, 127, 127 )
    , ( 255, 0, 0 )
    , ( 0, 255, 0 )
    , ( 255, 255, 0 )
    , ( 92, 92, 255 )
    , ( 255, 0, 255 )
    , ( 0, 255, 255 )
    , ( 255, 255, 255 )
    ]


themed : Int -> String -> String
themed value fallback =
    "var(--ansi-" ++ String.fromInt value ++ ", " ++ fallback ++ ")"


cubeLevel : Int -> Int
cubeLevel index =
    [ 0, 95, 135, 175, 215, 255 ]
        |> List.drop index
        |> List.head
        |> Maybe.withDefault 0


rgbCss : Int -> Int -> Int -> String
rgbCss red green blue =
    "rgb("
        ++ String.fromInt red
        ++ ", "
        ++ String.fromInt green
        ++ ", "
        ++ String.fromInt blue
        ++ ")"
