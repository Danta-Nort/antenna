// SPDX-License-Identifier: Apache-2.0
//! The emoji table of a call's 4 emoji (`docs/PROTOCOL.md` §26.10, D-186): 256 everyday pictures, so each byte of the
//! hash picks one and 4 emoji carry 32 bits (Telegram's call emoji carry about 33).
//!
//! Chosen to read the same everywhere and to be told apart at a glance: animals, plants, food and drink, weather and
//! sky, transport and places, everyday objects and sports. Each is one code point with emoji presentation by default
//! (no variation selector, no zero-width joiner), from Unicode 12 or earlier, so iOS, macOS, Android and Linux all draw
//! it; no flags, no skin tones, no hearts in different colors, no faces that differ only in expression, and no two
//! that look alike (one tree of each kind, one umbrella, one ice cream). The order is part of the protocol: never
//! reorder or replace an entry; a different table is a new context string.

/// The 256 emoji, indexed by one byte.
pub const CALL_EMOJI: [&str; 256] = [
    "\u{1F412}", // 0 monkey
    "\u{1F415}", // 1 dog
    "\u{1F98A}", // 2 fox
    "\u{1F408}", // 3 cat
    "\u{1F981}", // 4 lion
    "\u{1F405}", // 5 tiger
    "\u{1F40E}", // 6 horse
    "\u{1F984}", // 7 unicorn
    "\u{1F993}", // 8 zebra
    "\u{1F98C}", // 9 deer
    "\u{1F404}", // 10 cow
    "\u{1F416}", // 11 pig
    "\u{1F410}", // 12 goat
    "\u{1F411}", // 13 sheep
    "\u{1F42A}", // 14 camel
    "\u{1F992}", // 15 giraffe
    "\u{1F418}", // 16 elephant
    "\u{1F98F}", // 17 rhinoceros
    "\u{1F99B}", // 18 hippopotamus
    "\u{1F401}", // 19 mouse
    "\u{1F407}", // 20 rabbit
    "\u{1F994}", // 21 hedgehog
    "\u{1F987}", // 22 bat
    "\u{1F43B}", // 23 bear
    "\u{1F428}", // 24 koala
    "\u{1F43C}", // 25 panda
    "\u{1F998}", // 26 kangaroo
    "\u{1F983}", // 27 turkey
    "\u{1F413}", // 28 rooster
    "\u{1F426}", // 29 bird
    "\u{1F427}", // 30 penguin
    "\u{1F986}", // 31 duck
    "\u{1F989}", // 32 owl
    "\u{1F99C}", // 33 parrot
    "\u{1F438}", // 34 frog
    "\u{1F40A}", // 35 crocodile
    "\u{1F422}", // 36 turtle
    "\u{1F98E}", // 37 lizard
    "\u{1F40D}", // 38 snake
    "\u{1F409}", // 39 dragon
    "\u{1F40B}", // 40 whale
    "\u{1F42C}", // 41 dolphin
    "\u{1F41F}", // 42 fish
    "\u{1F421}", // 43 blowfish
    "\u{1F988}", // 44 shark
    "\u{1F419}", // 45 octopus
    "\u{1F41A}", // 46 shell
    "\u{1F40C}", // 47 snail
    "\u{1F98B}", // 48 butterfly
    "\u{1F41B}", // 49 caterpillar
    "\u{1F41C}", // 50 ant
    "\u{1F41D}", // 51 bee
    "\u{1F41E}", // 52 ladybug
    "\u{1F982}", // 53 scorpion
    "\u{1F980}", // 54 crab
    "\u{1F990}", // 55 shrimp
    "\u{1F338}", // 56 cherry blossom
    "\u{1F339}", // 57 rose
    "\u{1F33B}", // 58 sunflower
    "\u{1F337}", // 59 tulip
    "\u{1F33A}", // 60 hibiscus
    "\u{1F335}", // 61 cactus
    "\u{1F334}", // 62 palm tree
    "\u{1F332}", // 63 evergreen tree
    "\u{1F340}", // 64 four leaf clover
    "\u{1F341}", // 65 maple leaf
    "\u{1F344}", // 66 mushroom
    "\u{1F490}", // 67 bouquet
    "\u{1F331}", // 68 seedling
    "\u{1F347}", // 69 grapes
    "\u{1F349}", // 70 watermelon
    "\u{1F34A}", // 71 tangerine
    "\u{1F34B}", // 72 lemon
    "\u{1F34C}", // 73 banana
    "\u{1F34D}", // 74 pineapple
    "\u{1F34E}", // 75 apple
    "\u{1F350}", // 76 pear
    "\u{1F351}", // 77 peach
    "\u{1F352}", // 78 cherries
    "\u{1F353}", // 79 strawberry
    "\u{1F345}", // 80 tomato
    "\u{1F965}", // 81 coconut
    "\u{1F951}", // 82 avocado
    "\u{1F346}", // 83 eggplant
    "\u{1F954}", // 84 potato
    "\u{1F955}", // 85 carrot
    "\u{1F33D}", // 86 corn
    "\u{1F966}", // 87 broccoli
    "\u{1F35E}", // 88 bread
    "\u{1F950}", // 89 croissant
    "\u{1F968}", // 90 pretzel
    "\u{1F95E}", // 91 pancakes
    "\u{1F9C0}", // 92 cheese
    "\u{1F356}", // 93 meat on bone
    "\u{1F354}", // 94 hamburger
    "\u{1F35F}", // 95 fries
    "\u{1F355}", // 96 pizza
    "\u{1F32D}", // 97 hot dog
    "\u{1F96A}", // 98 sandwich
    "\u{1F32E}", // 99 taco
    "\u{1F95A}", // 100 egg
    "\u{1F373}", // 101 frying pan
    "\u{1F372}", // 102 pot of food
    "\u{1F957}", // 103 salad
    "\u{1F37F}", // 104 popcorn
    "\u{1F35C}", // 105 noodles
    "\u{1F35D}", // 106 spaghetti
    "\u{1F363}", // 107 sushi
    "\u{1F366}", // 108 ice cream
    "\u{1F369}", // 109 doughnut
    "\u{1F36A}", // 110 cookie
    "\u{1F382}", // 111 birthday cake
    "\u{1F36B}", // 112 chocolate bar
    "\u{1F36C}", // 113 candy
    "\u{1F36D}", // 114 lollipop
    "\u{1F36F}", // 115 honey pot
    "\u{2615}",  // 116 hot drink
    "\u{1F377}", // 117 wine glass
    "\u{1F378}", // 118 cocktail
    "\u{1F37A}", // 119 beer
    "\u{1F964}", // 120 cup with straw
    "\u{2B50}",  // 121 star
    "\u{1F319}", // 122 crescent moon
    "\u{1F315}", // 123 full moon
    "\u{1F30D}", // 124 globe
    "\u{1F30B}", // 125 volcano
    "\u{1F5FB}", // 126 mountain
    "\u{1F308}", // 127 rainbow
    "\u{26C4}",  // 128 snowman
    "\u{26A1}",  // 129 lightning
    "\u{1F525}", // 130 fire
    "\u{1F4A7}", // 131 droplet
    "\u{1F30A}", // 132 wave
    "\u{1F300}", // 133 cyclone
    "\u{2614}",  // 134 umbrella in rain
    "\u{1F320}", // 135 shooting star
    "\u{1F304}", // 136 sunrise
    "\u{1FA90}", // 137 ringed planet
    "\u{1F682}", // 138 locomotive
    "\u{1F684}", // 139 high-speed train
    "\u{1F68C}", // 140 bus
    "\u{1F691}", // 141 ambulance
    "\u{1F692}", // 142 fire engine
    "\u{1F693}", // 143 police car
    "\u{1F695}", // 144 taxi
    "\u{1F697}", // 145 car
    "\u{1F69A}", // 146 delivery truck
    "\u{1F69C}", // 147 tractor
    "\u{1F6B2}", // 148 bicycle
    "\u{1F6F5}", // 149 motor scooter
    "\u{1F6F9}", // 150 skateboard
    "\u{1F6A2}", // 151 ship
    "\u{26F5}",  // 152 sailboat
    "\u{2693}",  // 153 anchor
    "\u{1F6EB}", // 154 airplane
    "\u{1F681}", // 155 helicopter
    "\u{1F680}", // 156 rocket
    "\u{1F6F8}", // 157 flying saucer
    "\u{1F6F7}", // 158 sled
    "\u{1F3A0}", // 159 carousel
    "\u{1F3A1}", // 160 ferris wheel
    "\u{1F3A2}", // 161 roller coaster
    "\u{26FA}",  // 162 tent
    "\u{1F3E0}", // 163 house
    "\u{1F3F0}", // 164 castle
    "\u{1F5FC}", // 165 tower
    "\u{1F5FD}", // 166 statue of liberty
    "\u{26F2}",  // 167 fountain
    "\u{1F3ED}", // 168 factory
    "\u{1F6A6}", // 169 traffic light
    "\u{26FD}",  // 170 fuel pump
    "\u{231A}",  // 171 watch
    "\u{1F4F1}", // 172 phone
    "\u{1F4BB}", // 173 laptop
    "\u{1F4F7}", // 174 camera
    "\u{1F3A5}", // 175 movie camera
    "\u{1F4FA}", // 176 television
    "\u{1F4FB}", // 177 radio
    "\u{23F0}",  // 178 alarm clock
    "\u{231B}",  // 179 hourglass
    "\u{1F4A1}", // 180 light bulb
    "\u{1F526}", // 181 flashlight
    "\u{1F4DA}", // 182 books
    "\u{1F4E6}", // 183 package
    "\u{1F4CC}", // 184 pushpin
    "\u{1F4CE}", // 185 paperclip
    "\u{1F511}", // 186 key
    "\u{1F512}", // 187 lock
    "\u{1F528}", // 188 hammer
    "\u{1F527}", // 189 wrench
    "\u{1F9F2}", // 190 magnet
    "\u{1F52D}", // 191 telescope
    "\u{1F52C}", // 192 microscope
    "\u{1F6AA}", // 193 door
    "\u{1F6C1}", // 194 bathtub
    "\u{1F9F8}", // 195 teddy bear
    "\u{1F381}", // 196 gift
    "\u{1F388}", // 197 balloon
    "\u{1F389}", // 198 party popper
    "\u{1F380}", // 199 ribbon
    "\u{1F3C6}", // 200 trophy
    "\u{1F3C5}", // 201 medal
    "\u{26BD}",  // 202 soccer ball
    "\u{1F3C0}", // 203 basketball
    "\u{1F3C8}", // 204 american football
    "\u{26BE}",  // 205 baseball
    "\u{1F3BE}", // 206 tennis
    "\u{1F3D0}", // 207 volleyball
    "\u{1F3B3}", // 208 bowling
    "\u{1F3D3}", // 209 ping pong
    "\u{1F94A}", // 210 boxing glove
    "\u{1F3A3}", // 211 fishing pole
    "\u{1F3BF}", // 212 skis
    "\u{1F3AF}", // 213 target
    "\u{1F3B2}", // 214 die
    "\u{1F9E9}", // 215 puzzle piece
    "\u{1F3A8}", // 216 palette
    "\u{1F3B8}", // 217 guitar
    "\u{1F3B9}", // 218 piano
    "\u{1F3BA}", // 219 trumpet
    "\u{1F3BB}", // 220 violin
    "\u{1F941}", // 221 drum
    "\u{1F3A4}", // 222 microphone
    "\u{1F3A7}", // 223 headphones
    "\u{1F514}", // 224 bell
    "\u{1F4E3}", // 225 megaphone
    "\u{1F451}", // 226 crown
    "\u{1F3A9}", // 227 top hat
    "\u{1F393}", // 228 graduation cap
    "\u{1F9E2}", // 229 cap
    "\u{1F453}", // 230 glasses
    "\u{1F454}", // 231 necktie
    "\u{1F455}", // 232 t-shirt
    "\u{1F456}", // 233 jeans
    "\u{1F9E3}", // 234 scarf
    "\u{1F9E4}", // 235 gloves
    "\u{1F457}", // 236 dress
    "\u{1F45C}", // 237 handbag
    "\u{1F45F}", // 238 sneaker
    "\u{1F462}", // 239 boot
    "\u{1F48D}", // 240 ring
    "\u{1F48E}", // 241 gem
    "\u{1F4B0}", // 242 money bag
    "\u{1F9ED}", // 243 compass
    "\u{1F9F3}", // 244 suitcase
    "\u{1F9F6}", // 245 yarn
    "\u{1F9F9}", // 246 broom
    "\u{1F9FA}", // 247 basket
    "\u{1F9FC}", // 248 soap
    "\u{1F9FD}", // 249 sponge
    "\u{1F6D2}", // 250 shopping cart
    "\u{1F50B}", // 251 battery
    "\u{1F50C}", // 252 plug
    "\u{1F4E1}", // 253 satellite dish
    "\u{1F9EA}", // 254 test tube
    "\u{1F3EE}", // 255 lantern
];

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn table_has_256_distinct_single_code_point_emoji() {
        let set: HashSet<&str> = CALL_EMOJI.iter().copied().collect();
        assert_eq!(set.len(), 256, "every entry once");
        for e in CALL_EMOJI {
            let mut cs = e.chars();
            let c = cs.next().expect("one code point");
            assert!(cs.next().is_none(), "{e:?} is one code point");
            assert!(u32::from(c) >= 0x231A, "{e:?} is an emoji");
            assert!(
                !(0x1F1E6..=0x1F1FF).contains(&u32::from(c))
                    && !(0x1F3FB..=0x1F3FF).contains(&u32::from(c)),
                "no flag letters or skin tones"
            );
        }
    }
}
