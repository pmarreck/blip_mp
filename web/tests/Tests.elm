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
        , test "Resident multiplication deep links restore the tab and size" <|
            \_ -> Expect.equal ( "wire", 14 ) (destination "#benchmarks/wire/14")
        , test "Unknown destination defaults to the first measurement" <|
            \_ -> Expect.equal ( "mul", 0 ) (destination "#benchmarks/missing/-1")
        , test "A missing CPU ratio cannot become a win" <|
            \_ ->
                case D.decodeString decode """[{"key":"mul","name":"Multiply","dimension":"Operand","note":"","source":"report","date":"December 2026","points":[{"size":8,"blip":14,"gmp":7,"verdict":"UNBASELINED"}]}]""" of
                    Err _ ->
                        Expect.pass

                    Ok _ ->
                        Expect.fail "Accepted incomplete data"
        ]
