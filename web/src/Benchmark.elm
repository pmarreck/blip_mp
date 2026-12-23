module Benchmark exposing (Point, Series, decode, destination, view)

import Html exposing (Html, a, div, h2, h3, p, span, text)
import Html.Attributes exposing (attribute, class, href, id, style)
import Json.Decode as D exposing (Decoder)
import Svg
import Svg.Attributes as S


type alias Point =
    { size : Int
    , label : String
    , blip : Float
    , gmp : Float
    , ratio : Float
    , ratioMin : Float
    , ratioMax : Float
    , verdict : String
    }


type alias Series =
    { key : String
    , name : String
    , dimension : String
    , competitor : String
    , note : String
    , source : String
    , meta : String
    , linear : Bool
    , primary : Bool
    , points : List Point
    }


decodePoint : Decoder Point
decodePoint =
    D.map8 Point
        (D.field "size" D.int)
        (D.field "label" D.string)
        (D.field "blip" D.float)
        (D.field "gmp" D.float)
        (D.field "ratio" D.float)
        (D.field "ratioMin" D.float)
        (D.field "ratioMax" D.float)
        (D.field "verdict" D.string)



-- @big_o {"function":"Benchmark.decode","id":"series","n":"samples","work":"samples decoded","model":"O(n)"}


decode : Decoder (List Series)
decode =
    D.list
        (D.map8
            (\key name dimension competitor note source meta ( linear, primary, points ) ->
                Series key name dimension competitor note source meta linear primary points
            )
            (D.field "key" D.string)
            (D.field "name" D.string)
            (D.field "dimension" D.string)
            (D.field "competitor" D.string)
            (D.field "note" D.string)
            (D.field "source" D.string)
            (D.field "meta" D.string)
            (D.map3 (\l p pts -> ( l, p, pts ))
                (D.field "linear" D.bool)
                (D.field "primary" D.bool)
                (D.field "points" (D.list decodePoint))
            )
        )



-- @big_o {"function":"Benchmark.destination","id":"route","n":"fragment characters","work":"characters","model":"O(n)"}


destination : String -> ( String, Int )
destination fragment =
    case String.split "/" fragment of
        [ "#benchmarks", key, index ] ->
            if List.member key [ "small-i64", "mul-c", "wire-limbs", "wire", "mul-edge", "inv", "mul", "public", "div-wire", "small", "fft" ] then
                ( key, max 0 (Maybe.withDefault 0 (String.toInt index)) )

            else
                ( "small-i64", 4 )

        _ ->
            ( "small-i64", 4 )


link : String -> Int -> Html.Attribute msg
link key index =
    href ("#benchmarks/" ++ key ++ "/" ++ String.fromInt index)


fixed : Float -> String
fixed r =
    let
        value : Int
        value =
            round (r * 100)
    in
    String.fromInt (value // 100) ++ "." ++ String.padLeft 2 '0' (String.fromInt (modBy 100 value))



-- @big_o {"function":"Benchmark.view","id":"render_series","n":"sample count","work":"chart nodes","model":"O(n)"}


view : List Series -> String -> Html msg
view series fragment =
    let
        ( key, index ) =
            destination fragment

        active : Maybe Series
        active =
            List.head (List.filter (\s -> s.key == key) series)

        visibleTabs : List Series
        visibleTabs =
            List.filter (\s -> s.primary || s.key == key) series

        tab : Series -> Html msg
        tab s =
            a
                [ link s.key 0
                , attribute "aria-current"
                    (if key == s.key then
                        "true"

                     else
                        "false"
                    )
                ]
                [ text s.name ]
    in
    div [ id "benchmarks", class "panel" ]
        [ div [ class "panel-head" ]
            [ h2 [] [ text "blip_mp vs GMP" ]
            , div [ class "tabs" ] (List.map tab visibleTabs)
            ]
        , case active of
            Just s ->
                case s.points of
                    first :: _ ->
                        let
                            i : Int
                            i =
                                if index < List.length s.points then
                                    index

                                else
                                    0
                        in
                        chart s i (List.head (List.drop i s.points) |> Maybe.withDefault first)

                    [] ->
                        text "No measurements for this operation."

            Nothing ->
                text "The requested series is unavailable."
        ]


timeText : Float -> String
timeText ns =
    if ns >= 1000000 then
        fixed (ns / 1000000) ++ " ms"

    else if ns >= 1000 then
        fixed (ns / 1000) ++ " µs"

    else
        fixed ns ++ " ns"


percent : Float -> String
percent n =
    String.fromFloat n ++ "%"



-- @big_o {"function":"Benchmark.chart","id":"chart","n":"samples","work":"coordinates","model":"O(n)"}


chart : Series -> Int -> Point -> Html msg
chart s index point =
    let
        count : Int
        count =
            List.length s.points

        times : List Float
        times =
            List.concatMap (\p -> [ p.blip, p.gmp ]) s.points

        low : Int
        low =
            floor (logBase 10 (Maybe.withDefault 1 (List.minimum times)))

        high : Int
        high =
            max (low + 1) (ceiling (logBase 10 (Maybe.withDefault 1 (List.maximum times))))

        start : Float
        start =
            toFloat (Maybe.withDefault 1 (List.minimum (List.map .size s.points)))

        end : Float
        end =
            toFloat (Maybe.withDefault 2 (List.maximum (List.map .size s.points)))

        x : Int -> Float
        x size =
            if s.linear then
                if end <= start then
                    50

                else
                    100 * (toFloat size - start) / (end - start)

            else
                100 * (logBase 2 (toFloat size / start) / logBase 2 (end / start))

        y : Float -> Float
        y ns =
            100 * (toFloat high - logBase 10 ns) / toFloat (high - low)

        line : (Point -> Float) -> String -> Svg.Svg msg
        line get color =
            let
                coord : Point -> String
                coord v =
                    String.fromFloat (x v.size) ++ "," ++ String.fromFloat (y (get v))
            in
            Svg.polyline
                [ S.points (String.join " " (List.map coord s.points))
                , S.class color
                , S.fill "none"
                , S.strokeLinejoin "round"
                , attribute "vector-effect" "non-scaling-stroke"
                ]
                []

        dot : Int -> Point -> Html msg
        dot i sample =
            let
                detail : String
                detail =
                    sample.label ++ " · blip_mp " ++ timeText sample.blip ++ " · " ++ s.competitor ++ " " ++ timeText sample.gmp
            in
            a
                [ link s.key i
                , class
                    (if index == i then
                        "dot selected"

                     else
                        "dot"
                    )
                , style "left" (percent (x sample.size))
                , style "top" (percent (y sample.blip))
                , attribute "aria-label" detail
                , attribute "title" detail
                ]
                [ span [ class "gmp-mark", style "top" (String.fromFloat (y sample.gmp - y sample.blip) ++ "cqh") ] [] ]

        ticks : List (Html msg)
        ticks =
            if s.linear then
                List.map
                    (\( sz, lbl ) -> span [ class "tick", style "left" (percent (x sz)) ] [ text lbl ])
                    [ ( 1, "1–127" ), ( 5, "signed32" ), ( 7, "edges" ), ( 8, "promo 40b" ), ( 11, "promo edges" ) ]

            else
                let
                    sizes : List Int
                    sizes =
                        case s.key of
                            "mul-c" ->
                                [ 8, 64, 512, 4096, 32768, 131072 ]

                            "mul" ->
                                [ 8, 64, 512, 4096, 32768, 131072 ]

                            "wire" ->
                                [ 8, 64, 512, 4096, 32768, 131072 ]

                            "wire-limbs" ->
                                [ 8, 64, 512, 4096, 32768, 131072 ]

                            "mul-edge" ->
                                [ 9, 17, 31, 64, 129, 384 ]

                            "inv" ->
                                [ 16, 32, 64, 128, 256 ]

                            "fft" ->
                                [ 16384, 32768, 65536, 131072, 262144 ]

                            "public" ->
                                [ 8, 32, 128, 512, 2048, 8192, 16384 ]

                            "div-wire" ->
                                [ 8, 32, 128, 512, 2048, 8192, 16384 ]

                            _ ->
                                [ 8, 16, 64, 256, 1024, 4096 ]
                in
                List.map (\size -> span [ class "tick", style "left" (percent (x size)) ] [ text (String.fromInt size) ]) sizes

        grid : Int -> Html msg
        grid power =
            let
                unit : String
                unit =
                    if power >= 6 then
                        " ms"

                    else if power >= 3 then
                        " µs"

                    else
                        " ns"
            in
            div [ class "gridline", style "top" (percent (y (10 ^ toFloat power))) ]
                [ span [] [ text (String.fromInt (10 ^ modBy 3 power) ++ unit) ] ]

        step : Int -> String -> String -> Html msg
        step delta label title =
            a [ link s.key (modBy count (index + delta)), attribute "aria-label" title ] [ text label ]

        row : String -> String -> Float -> Html msg
        row color name ns =
            div [] [ span [ class color ] [ text name ], Html.strong [] [ text (timeText ns) ] ]

        isNearParity : Bool
        isNearParity =
            point.ratio >= 0.97 && point.ratio <= 1.03

        ratioClass : String
        ratioClass =
            if isNearParity then
                "tie"

            else if point.ratio < 0.97 then
                "win"

            else
                ""

        spreadText : String
        spreadText =
            "[" ++ fixed point.ratioMin ++ "×–" ++ fixed point.ratioMax ++ "×]"

        speedSummary : String
        speedSummary =
            if isNearParity then
                "Near parity (±3% tie band) · paired median " ++ spreadText

            else if point.ratio < 0.97 then
                fixed (1.0 / point.ratio) ++ "× faster than " ++ s.competitor ++ " · paired median " ++ spreadText

            else
                "blip_mp / " ++ s.competitor ++ " · paired median " ++ spreadText

        axisLabel : String
        axisLabel =
            if s.linear then
                s.dimension ++ " · vertical axis logarithmic"

            else
                s.dimension ++ " (bytes) · both axes logarithmic"
    in
    div []
        [ div [ class "compare" ]
            [ div [ class "plot" ]
                [ div [ class "legend" ] [ span [ class "blue" ] [ text "blip_mp" ], span [ class "gold" ] [ text s.competitor ], span [ class "lower" ] [ text "CPU time per call (medians)" ] ]
                , div [ class "axes" ]
                    (List.map grid (List.range low high)
                        ++ [ Svg.svg [ S.viewBox "0 0 100 100", S.preserveAspectRatio "none", S.class "line" ]
                                [ line .blip "blip-line", line .gmp "gmp-line" ]
                           , div [ class "guide", style "left" (percent (x point.size)) ] []
                           ]
                        ++ List.indexedMap dot s.points
                        ++ ticks
                    )
                , p [ class "axis-name" ] [ text axisLabel ]
                ]
            , div [ class "readout", attribute "aria-live" "polite" ]
                [ div [ class "read-head" ] [ span [] [ text point.label ], div [ class "steps" ] [ step -1 "←" "Previous point", step 1 "→" "Next point" ] ]
                , div [ class "times" ] [ row "blue" "blip_mp (median)" point.blip, row "gold" (s.competitor ++ " (median)") point.gmp ]
                , h3 [ class ratioClass ] [ text (fixed point.ratio ++ "×") ]
                , p [ class "change" ] [ text speedSummary ]
                , p [ class "note" ] [ text s.note ]
                , a [ class "source", href s.source ] [ text "View audit record ↗" ]
                ]
            ]
        , div [ class "caption" ] [ text "Lines plot component medians across 5 processes. Headline ratios are paired sample medians with 5-process [min–max] spread; ratios within ±3% (0.97×–1.03×) are marked near parity. Use the arrows for adjacent points." ]
        , div [ class "cohort" ] [ text (String.toLower point.verdict ++ " · " ++ s.meta) ]
        ]
