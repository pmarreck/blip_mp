module Benchmark exposing (Point, Series, decode, destination, view)

import Html exposing (Html, a, div, h2, h3, p, span, text)
import Html.Attributes exposing (attribute, class, href, id, style)
import Json.Decode as D exposing (Decoder)
import Svg
import Svg.Attributes as S


type alias Point =
    { size : Int, ratio : Float, verdict : String }


type alias Series =
    { key : String, name : String, dimension : String, note : String, source : String, points : List Point }



-- @big_o {"function":"Benchmark.decode","id":"series","n":"samples","work":"samples decoded","model":"O(n)"}


decode : Decoder (List Series)
decode =
    D.list
        (D.map6 Series
            (D.field "key" D.string)
            (D.field "name" D.string)
            (D.field "dimension" D.string)
            (D.field "note" D.string)
            (D.field "source" D.string)
            (D.field "points" (D.list (D.map3 Point (D.field "size" D.int) (D.field "ratio" D.float) (D.field "verdict" D.string))))
        )



-- @big_o {"function":"Benchmark.destination","id":"route","n":"fragment characters","work":"characters","model":"O(n)"}


destination : String -> ( String, Int )
destination fragment =
    case String.split "/" fragment of
        [ "#benchmarks", key, index ] ->
            if List.member key [ "small", "public", "fft" ] then
                ( key, max 0 (Maybe.withDefault 0 (String.toInt index)) )

            else
                ( "small", 0 )

        _ ->
            ( "small", 0 )


link : String -> Int -> Html.Attribute msg
link key index =
    href ("#benchmarks/" ++ key ++ "/" ++ String.fromInt index)


ratioText : Float -> String
ratioText r =
    let
        value : Int
        value =
            round (r * 100)
    in
    String.fromInt (value // 100) ++ "." ++ String.padLeft 2 '0' (String.fromInt (modBy 100 value)) ++ "×"



-- @big_o {"function":"Benchmark.view","id":"render_series","n":"sample count","work":"chart nodes","model":"O(n)"}


view : List Series -> String -> Html msg
view series fragment =
    let
        ( key, index ) =
            destination fragment

        active : Maybe Series
        active =
            List.head (List.filter (\s -> s.key == key) series)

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
            , div [ class "tabs" ] (List.map tab series)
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



-- @big_o {"function":"Benchmark.chart","id":"chart","n":"samples","work":"coordinates","model":"O(n)"}


chart : Series -> Int -> Point -> Html msg
chart s index point =
    let
        limit : Int
        limit =
            if s.key == "small" then
                4

            else if s.key == "fft" then
                10

            else
                12

        count : Int
        count =
            List.length s.points

        x : Int -> Float
        x i =
            100 * toFloat i / toFloat (count - 1)

        y : Float -> Float
        y v =
            100 * (1 - v / toFloat limit)

        percent : Float -> String
        percent n =
            String.fromFloat n ++ "%"

        coord : Int -> Point -> String
        coord i v =
            String.fromFloat (x i) ++ "," ++ String.fromFloat (y v.ratio)

        line : String
        line =
            String.join " " (List.indexedMap coord s.points)

        dot : Int -> Point -> Html msg
        dot i sample =
            let
                label : String
                label =
                    String.fromInt sample.size

                detail : String
                detail =
                    label ++ " bytes · " ++ ratioText sample.ratio ++ " GMP"
            in
            a
                [ link s.key i
                , class
                    ("dot"
                        ++ (if index == i then
                                " selected"

                            else
                                ""
                           )
                    )
                , style "left" (percent (x i))
                , style "top" (percent (y sample.ratio))
                , attribute "aria-label" detail
                , attribute "title" detail
                ]
                []

        tick : Int -> Point -> Html msg
        tick i sample =
            span
                [ class
                    ("tick"
                        ++ (if i == count - 1 then
                                " last"

                            else
                                ""
                           )
                    )
                , style "left" (percent (x i))
                ]
                [ text (String.fromInt sample.size) ]

        grid : Int -> Html msg
        grid v =
            div [ class "gridline", style "top" (percent (y (toFloat v))) ] [ span [] [ text (String.fromInt v ++ "×") ] ]

        change : String
        change =
            String.fromInt (round (100 * abs (1 - point.ratio)))
                ++ (if point.ratio < 1 then
                        "% less CPU time"

                    else
                        "% more CPU time"
                   )

        step : Int -> String -> String -> Html msg
        step delta label title =
            a [ link s.key (modBy count (index + delta)), attribute "aria-label" title ] [ text label ]
    in
    div []
        [ div [ class "compare" ]
            [ div [ class "plot" ]
                [ div [ class "legend" ] [ span [ class "blue" ] [ text "blip_mp" ], span [ class "gold" ] [ text "GMP" ], span [ class "lower" ] [ text "Lower is better ↓" ] ]
                , div [ class "axes" ]
                    (List.map grid
                        (if limit == 10 then
                            [ 0, 2, 4, 6, 8, 10 ]

                         else
                            List.map (\i -> i * (limit // 4)) (List.range 0 4)
                        )
                        ++ [ Svg.svg [ S.viewBox "0 0 100 100", S.preserveAspectRatio "none", S.class "line" ]
                                [ Svg.defs [] [ Svg.linearGradient [ S.id "wash", S.x1 "0", S.x2 "0", S.y1 "0", S.y2 "1" ] [ Svg.stop [ S.offset "0%", S.stopColor "#3060ff", S.stopOpacity "0.23" ] [], Svg.stop [ S.offset "100%", S.stopColor "#3060ff", S.stopOpacity "0.015" ] [] ] ]
                                , Svg.polygon [ S.points ("0,100 " ++ line ++ " 100,100"), S.fill "url(#wash)" ] []
                                , Svg.polyline [ S.points line, S.stroke "#295cf3", S.strokeWidth "3", S.fill "none", S.strokeLinejoin "round", Html.Attributes.attribute "vector-effect" "non-scaling-stroke" ] []
                                ]
                           , div [ class "baseline", style "top" (percent (y 1)) ] []
                           , div [ class "guide", style "left" (percent (x index)) ] []
                           ]
                        ++ List.indexedMap dot s.points
                        ++ List.indexedMap tick s.points
                    )
                , p [ class "axis-name" ] [ text (s.dimension ++ " (bytes) · sampled sizes") ]
                ]
            , div [ class "readout", attribute "aria-live" "polite" ]
                [ div [ class "read-head" ] [ span [] [ text (String.fromInt point.size ++ " bytes") ], div [ class "steps" ] [ step -1 "←" "Previous size", step 1 "→" "Next size" ] ]
                , h3 [] [ text (ratioText point.ratio) ]
                , p [ class "change" ] [ text ("blip_mp used " ++ change ++ " than GMP.") ]
                , p [ class "note" ] [ text s.note ]
                , a [ class "source", href s.source ] [ text "View measurements ↗" ]
                ]
            ]
        , div [ class "caption" ] [ text ("Median paired CPU time · GMP = 1× · 1 CPU · " ++ String.toLower point.verdict ++ " · October 2026") ]
        ]
