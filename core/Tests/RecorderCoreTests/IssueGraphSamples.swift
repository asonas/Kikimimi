import Foundation
@testable import RecorderCore

/// A long meeting's map, written the way the model would and read by `parse`. Every topic holds three points, three
/// questions (the first two settled by a decision, the first decision starting an action) and a link from each point
/// to its question: ten nodes a topic, so 30 topics are 300 nodes.
func largeIssueGraph(topics count: Int = 30) throws -> IssueGraph {
    var nodes: [String] = [], edges: [String] = []
    for i in 1...count {
        let topic = "t\(i)", owner = i.isMultiple(of: 2) ? "戸田" : "佐倉"
        nodes.append(#"{"id":"\#(topic)","kind":"topic","text":"話題\#(i)"}"#)
        for k in 1...3 {
            nodes.append(#"{"id":"p\#(i)_\#(k)","kind":"point","topic":"\#(topic)","speaker":"相手","text":"話題\#(i)の発言\#(k)"}"#)
            nodes.append(#"{"id":"q\#(i)_\#(k)","kind":"open","topic":"\#(topic)","text":"話題\#(i)の問い\#(k)"}"#)
            edges.append(#"{"from":"p\#(i)_\#(k)","rel":"関連","to":"q\#(i)_\#(k)"}"#)
        }
        for k in 1...2 {
            nodes.append(#"{"id":"d\#(i)_\#(k)","kind":"decision","topic":"\#(topic)","text":"話題\#(i)の決定\#(k)"}"#)
            edges.append(#"{"from":"q\#(i)_\#(k)","rel":"決着","to":"d\#(i)_\#(k)"}"#)
        }
        nodes.append(#"{"id":"a\#(i)","kind":"action","topic":"\#(topic)","who":"\#(owner)","due":"2/\#(i)","text":"話題\#(i)の作業"}"#)
        edges.append(#"{"from":"d\#(i)_1","rel":"次の作業","to":"a\#(i)"}"#)
    }
    return try IssueGraph.parse(Data(#"{"nodes":[\#(nodes.joined(separator: ","))],"edges":[\#(edges.joined(separator: ","))]}"#.utf8))
}
