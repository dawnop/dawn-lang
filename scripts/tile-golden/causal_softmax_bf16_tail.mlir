cuda_tile.module @m {
  entry @causal_softmax_bf16_tail(%arg0: tile<ptr<bf16>>, %arg1: tile<i32>, %arg2: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %3 = make_tensor_view %2, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xbf16, strides=[257, 1]>
    %4 = make_partition_view %3 : partition_view<tile=(1x512), padding_value = neg_inf, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>
    %5, %6, %7 = get_tile_block_id : tile<i32>
    %8, %9 = load_view_tko weak %4[%5, %1] token=%0 : partition_view<tile=(1x512), padding_value = neg_inf, tensor_view<17x257xbf16, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x512xbf16>, token
    %10 = ftof %8 rounding<nearest_even> : tile<1x512xbf16> -> tile<1x512xf32>
    %11 = constant <i32: 512> : tile<i32>
    %12 = muli %1, %11 : tile<i32>
    %13 = reshape %12 : tile<i32> -> tile<1x1xi32>
    %14 = broadcast %13 : tile<1x1xi32> -> tile<1x512xi32>
    %15 = iota : tile<1xi32>
    %16 = reshape %15 : tile<1xi32> -> tile<1x1xi32>
    %17 = broadcast %16 : tile<1x1xi32> -> tile<1x512xi32>
    %18 = constant <i32: 0> : tile<1x512xi32>
    %19 = muli %17, %18 : tile<1x512xi32>
    %20 = addi %14, %19 : tile<1x512xi32>
    %21 = iota : tile<512xi32>
    %22 = reshape %21 : tile<512xi32> -> tile<1x512xi32>
    %23 = addi %20, %22 : tile<1x512xi32>
    %24, %25, %26 = get_tile_block_id : tile<i32>
    %27 = addi %24, %arg1 : tile<i32>
    %28 = reshape %27 : tile<i32> -> tile<1x1xi32>
    %29 = broadcast %28 : tile<1x1xi32> -> tile<1x512xi32>
    %30 = cmpi less_than_or_equal %23, %29, signed : tile<1x512xi32> -> tile<1x512xi1>
    %31 = constant <f32: -Infinity> : tile<1x512xf32>
    %32 = select %30, %10, %31 : tile<1x512xi1>, tile<1x512xf32>
    %33 = reshape %32 : tile<1x512xf32> -> tile<512xf32>
    %34 = reduce %33 dim=0 identities=[-Infinity : f32] : tile<512xf32> -> tile<f32> (%35: tile<f32>, %36: tile<f32>) {
      %37 = maxf %35, %36 : tile<f32>
      yield %37 : tile<f32>
    }
    %38 = reshape %34 : tile<f32> -> tile<1x1xf32>
    %39 = broadcast %38 : tile<1x1xf32> -> tile<1x512xf32>
    %40 = subf %32, %39 rounding<nearest_even> : tile<1x512xf32>
    %41 = exp %40 : tile<1x512xf32>
    %42 = reshape %41 : tile<1x512xf32> -> tile<512xf32>
    %43 = reduce %42 dim=0 identities=[0.0 : f32] : tile<512xf32> -> tile<f32> (%44: tile<f32>, %45: tile<f32>) {
      %46 = addf %44, %45 rounding<nearest_even> : tile<f32>
      yield %46 : tile<f32>
    }
    %47 = reshape %43 : tile<f32> -> tile<1x1xf32>
    %48 = broadcast %47 : tile<1x1xf32> -> tile<1x512xf32>
    %49 = divf %41, %48 rounding<nearest_even> : tile<1x512xf32>
    %50 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %51 = make_tensor_view %50, shape = [17, 257], strides = [257, 1] : tensor_view<17x257xf32, strides=[257, 1]>
    %52 = make_partition_view %51 : partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>
    %53, %54, %55 = get_tile_block_id : tile<i32>
    %56 = store_view_tko weak %49, %52[%5, %54] token=%0 : tile<1x512xf32>, partition_view<tile=(1x512), padding_value = zero, tensor_view<17x257xf32, strides=[257, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
