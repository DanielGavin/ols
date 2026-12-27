package odinfmt_test

a :: proc() {
	#unroll    for x   in xs {}
			#unroll( 2 )   for x,i in xs   {}
	lbl:   #unroll(N) for a,b,lane in xs {}
	#unroll(4) for i := 0; i<4; i+=1 {}
}
