/// Something to read aloud for the two-microphone test. Written for it: everyday talk with
/// invented names, numbers as words, and a wide spread of consonants, so what a recognizer hears
/// can be scored against exactly what was on the screen.
///
/// A clip's `passage_id` and `reference_text` name these, so an id keeps its words: a changed
/// passage takes a new id.
public struct DualMicPassage: Equatable, Sendable, Identifiable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }

    public static let all: [DualMicPassage] = [
        DualMicPassage(
            id: "p01",
            text: """
                Dana and I are thinking about driving up to the lake on Saturday if the weather \
                holds. We would leave around eight, stop for coffee on the way, and still get \
                there before the parking lot fills up. Sam has the big cooler, so that takes \
                care of the drinks and the fruit. I will pack sandwiches, chips, and those \
                ginger cookies from the shop on Fifth Street. The only thing we have not figured \
                out is the dog. She hates long car rides, so maybe my sister can watch her.
                """),
        DualMicPassage(
            id: "p02",
            text: """
                I have a few things to do before the shops close. First I need to drop off the \
                package at the post office, because it has to go out by five. Then I want to \
                pick up my blue jacket and get a spare key made for Oliver. If there is time \
                after that, I will stop at the market for milk, eggs, tomatoes, and a loaf of \
                that thick brown bread. Can you check whether we still have rice? I thought \
                there was half a bag on the top shelf.
                """),
        DualMicPassage(
            id: "p03",
            text: """
                The meeting went better than I expected. Everyone agreed that the first version \
                should be simple, and that we can add the other features later. Sam is going to \
                finish the budget by Thursday, and I said I would write a short summary for the \
                rest of the team. The part that still worries me is the schedule. We have six \
                weeks, but two of those are over the holidays, so it is really closer to four. I \
                think we should pick the three most important things and do them well.
                """),
        DualMicPassage(
            id: "p04",
            text: """
                Start by chopping two onions and frying them slowly in olive oil until they are \
                soft and sweet. That takes about fifteen minutes, so do not rush it. Then add \
                the garlic, a spoonful of tomato paste, and a pinch of red pepper. After a \
                minute, pour in the chicken stock and the white beans, and let the whole pot \
                simmer while you make the toast. Taste it before you add salt. At the very end, \
                squeeze in half a lemon and throw a big handful of fresh parsley on top.
                """),
        DualMicPassage(
            id: "p05",
            text: """
                Hi, this is a message for Dana. I am calling about the table you listed for sale \
                last week. If it is still available, I would love to come and see it, maybe \
                Tuesday after work or any time on Friday. I have a truck, so I can take it away \
                the same day. Could you tell me how wide it is? The space in our kitchen is just \
                under five feet, and I want to be sure that it fits. Call me back at this \
                number, or send a text. Thanks so much.
                """),
        DualMicPassage(
            id: "p06",
            text: """
                When you come out of the station, turn left and walk past the bank until you \
                reach the traffic light. Cross the street there and keep going for three blocks. \
                You will see a small park with a fountain on your right, and just after that \
                there is a bakery with a yellow door. Our building is the tall brick one behind \
                it. The front bell has been broken since March, so please call me when you get \
                close. If you pass the school, you have gone too far.
                """),
        DualMicPassage(
            id: "p07",
            text: """
                The kitchen sink is leaking again, and this time I think it is the pipe at the \
                back. I put a bucket under it before I left this morning, and by lunch it was \
                already half full. The plumber can come tomorrow between nine and twelve, but \
                one of us has to be home to let them in. I have a call at ten that I cannot \
                move. Could you work from the house until noon? In the meantime, please do not \
                use the dishwasher, and check that the floor is dry.
                """),
        DualMicPassage(
            id: "p08",
            text: """
                I finally bought new running shoes, and I wish I had done it months ago. The \
                person in the shop watched me jog up and down the path outside, then brought out \
                four pairs to try. The first two pinched my toes, and the third felt like \
                walking on a mattress. The last pair was perfect, and it was on sale for sixty \
                dollars. I took them out this morning for a short loop around the park. My knees \
                feel fine, my feet are happy, and I did not have to stop.
                """),
        DualMicPassage(
            id: "p09",
            text: """
                Oliver has a soccer game at half past ten on Sunday, and it is our turn to bring \
                the snacks. There are fourteen kids on the team, so I thought we could do orange \
                slices, cheese sticks, and small bottles of water. The field is the one behind \
                the fire station, not the one we went to last time. It gets windy up there, so \
                bring a thick jacket and something to sit on. After the game, a few of the \
                families are going out for pizza, and we could join them.
                """),
        DualMicPassage(
            id: "p10",
            text: """
                Our train was supposed to leave at six, but it sat at the platform for almost \
                forty minutes. In the end someone came through and said there was a problem with \
                one of the doors, and that we should all move to the front four cars. So \
                everyone picked up their bags and shuffled along together. I ended up next to a \
                teacher who was on the way to visit friends at the beach. We talked the whole \
                trip, and I got the name of a very good fish place near the harbor.
                """),
        DualMicPassage(
            id: "p11",
            text: """
                The tomatoes are doing really well this year, but something keeps eating the \
                lettuce. I thought it was rabbits, so I put up a short fence, and the next day \
                three more plants were gone. Then Sam pointed out the tiny silver trails on the \
                path, so now I am fairly sure it is snails. I would rather not use anything \
                harsh, since the cat likes to sleep back there. If they come back, I will just \
                grow the lettuce in pots on the porch and leave the rest to them.
                """),
        DualMicPassage(
            id: "p12",
            text: """
                I am trying to plan dinner for Friday, and I keep changing my mind. There will \
                be seven of us, and Dana does not eat meat, so I was thinking of a big vegetable \
                curry with rice and flat bread. Sam offered to bring dessert, probably that \
                chocolate cake with the cherries. We need two more chairs, but I can borrow \
                those from next door. If you get here around five, you can help me chop things \
                and set the table. Please do not bring anything except maybe some ice.
                """),
        DualMicPassage(
            id: "p13",
            text: """
                We need to move the desk before the new bed arrives on Wednesday. I measured the \
                hallway, and it should just fit if we take the legs off first and tip it on its \
                side. The tricky part is the corner by the bathroom, where the ceiling gets low. \
                I asked Oliver to come over after work, because with three people it will take \
                ten minutes instead of an hour. Could you clear the books off the shelf and put \
                them in those empty boxes? Then we will have a path to the door.
                """),
        DualMicPassage(
            id: "p14",
            text: """
                I called the dentist to change my appointment, and they had nothing free until \
                the end of next month. Then, just as I was about to hang up, someone else \
                canceled, so now I am going this Thursday at a quarter past three. That means I \
                cannot pick up the kids from school. Would you be able to do it? They finish at \
                three, and they usually wait on the steps by the front gate. I should be home by \
                five at the latest, and I will bring something for dinner.
                """),
        DualMicPassage(
            id: "p15",
            text: """
                I took my old bike to the shop on the corner, expecting the worst. The chain \
                kept slipping, the brakes squeaked, and the back tire went flat every few days. \
                They looked it over and said that the frame is still in great shape. A new \
                chain, fresh brake pads, and two tires would cost about ninety dollars, which is \
                far less than a new bike. I said yes, and it will be ready on Friday. Now I just \
                need a better lock, because mine takes both hands to open.
                """),
        DualMicPassage(
            id: "p16",
            text: """
                Let me tell you what happened with the phone company. They charged me twice for \
                the same month, so I called, and I was on hold for thirty minutes before anyone \
                picked up. The person I spoke to was very kind, and found the mistake right \
                away. They said I would get the money back within ten days. While I was there, I \
                asked if there was a cheaper plan, and it turns out there is. It has the same \
                service, and it saves me eighteen dollars a month.
                """),
    ]
}
