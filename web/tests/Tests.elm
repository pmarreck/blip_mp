module Tests exposing (suite)

import Benchmark exposing (decode, destination)
import Expect
import Json.Decode as D
import Test exposing (Test, describe, test)


suite : Test
suite =
    describe "Published comparisons"
        [ test "A copied chart URL restores the size" <|
            \_ -> Expect.equal ( "fft", 7 ) (destination "#benchmarks/fft/7")
        , test "Unknown destination defaults to the first measurement" <|
            \_ -> Expect.equal ( "small", 0 ) (destination "#benchmarks/missing/-1")
        , test "A missing CPU ratio cannot become a win" <|
            \_ ->
                case D.decodeString decode """[{"key":"small","name":"Division","dimension":"Dividend","note":"","source":"report","points":[{"size":8,"blip":25,"gmp":30,"verdict":"UNBASELINED"}]}]""" of
                    Err _ ->
                        Expect.pass

                    Ok _ ->
                        Expect.fail "Accepted incomplete data"
        ]
