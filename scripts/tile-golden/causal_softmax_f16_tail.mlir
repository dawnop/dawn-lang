cuda_tile.module @m {
  entry @causal_softmax_f16_tail(%arg0: tile<ptr<f16>>, %arg1: tile<i32>, %arg2: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 2> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: -Infinity> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6, %7 = for %8 in (%1 to %2, step %3) : tile<i32> iter_values(%9 = %4, %10 = %5) -> (tile<f32>, tile<f32>) {
      %11 = assume div_by<16>, %arg0 : tile<ptr<f16>>
      %12 = make_tensor_view %11, shape = [3, 1539], strides = [1539, 1] : tensor_view<3x1539xf16, strides=[1539, 1]>
      %13 = make_partition_view %12 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<3x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>
      %14, %15, %16 = get_tile_block_id : tile<i32>
      %17, %18 = load_view_tko weak %13[%14, %8] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<3x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
      %19 = ftof %17 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
      %20 = constant <i32: 1024> : tile<i32>
      %21 = muli %8, %20 : tile<i32>
      %22 = reshape %21 : tile<i32> -> tile<1x1xi32>
      %23 = broadcast %22 : tile<1x1xi32> -> tile<1x1024xi32>
      %24 = iota : tile<1xi32>
      %25 = reshape %24 : tile<1xi32> -> tile<1x1xi32>
      %26 = broadcast %25 : tile<1x1xi32> -> tile<1x1024xi32>
      %27 = constant <i32: 0> : tile<1x1024xi32>
      %28 = muli %26, %27 : tile<1x1024xi32>
      %29 = addi %23, %28 : tile<1x1024xi32>
      %30 = iota : tile<1024xi32>
      %31 = reshape %30 : tile<1024xi32> -> tile<1x1024xi32>
      %32 = addi %29, %31 : tile<1x1024xi32>
      %33, %34, %35 = get_tile_block_id : tile<i32>
      %36 = addi %33, %arg1 : tile<i32>
      %37 = reshape %36 : tile<i32> -> tile<1x1xi32>
      %38 = broadcast %37 : tile<1x1xi32> -> tile<1x1024xi32>
      %39 = cmpi less_than_or_equal %32, %38, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %40 = constant <f32: -Infinity> : tile<1x1024xf32>
      %41 = select %39, %19, %40 : tile<1x1024xi1>, tile<1x1024xf32>
      %42 = reshape %41 : tile<1x1024xf32> -> tile<1024xf32>
      %43 = reduce %42 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%44: tile<f32>, %45: tile<f32>) {
        %46 = maxf %44, %45 : tile<f32>
        yield %46 : tile<f32>
      }
      %47 = maxf %9, %43 : tile<f32>
      %48 = subf %9, %47 rounding<nearest_even> : tile<f32>
      %49 = exp %48 : tile<f32>
      %50 = reshape %47 : tile<f32> -> tile<1x1xf32>
      %51 = broadcast %50 : tile<1x1xf32> -> tile<1x1024xf32>
      %52 = subf %41, %51 rounding<nearest_even> : tile<1x1024xf32>
      %53 = exp %52 : tile<1x1024xf32>
      %54 = reshape %53 : tile<1x1024xf32> -> tile<1024xf32>
      %55 = reduce %54 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%56: tile<f32>, %57: tile<f32>) {
        %58 = addf %56, %57 rounding<nearest_even> : tile<f32>
        yield %58 : tile<f32>
      }
      %59 = mulf %10, %49 rounding<nearest_even> : tile<f32>
      %60 = addf %59, %55 rounding<nearest_even> : tile<f32>
      continue %47, %60 : tile<f32>, tile<f32>
    }
    %61 = constant <i32: 0> : tile<i32>
    %62 = assume div_by<16>, %arg0 : tile<ptr<f16>>
    %63 = make_tensor_view %62, shape = [3, 1539], strides = [1539, 1] : tensor_view<3x1539xf16, strides=[1539, 1]>
    %64 = make_partition_view %63 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<3x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>
    %65, %66, %67 = get_tile_block_id : tile<i32>
    %68, %69 = load_view_tko weak %64[%65, %61] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<3x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
    %70 = ftof %68 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
    %71 = constant <i32: 1024> : tile<i32>
    %72 = muli %61, %71 : tile<i32>
    %73 = reshape %72 : tile<i32> -> tile<1x1xi32>
    %74 = broadcast %73 : tile<1x1xi32> -> tile<1x1024xi32>
    %75 = iota : tile<1xi32>
    %76 = reshape %75 : tile<1xi32> -> tile<1x1xi32>
    %77 = broadcast %76 : tile<1x1xi32> -> tile<1x1024xi32>
    %78 = constant <i32: 0> : tile<1x1024xi32>
    %79 = muli %77, %78 : tile<1x1024xi32>
    %80 = addi %74, %79 : tile<1x1024xi32>
    %81 = iota : tile<1024xi32>
    %82 = reshape %81 : tile<1024xi32> -> tile<1x1024xi32>
    %83 = addi %80, %82 : tile<1x1024xi32>
    %84, %85, %86 = get_tile_block_id : tile<i32>
    %87 = addi %84, %arg1 : tile<i32>
    %88 = reshape %87 : tile<i32> -> tile<1x1xi32>
    %89 = broadcast %88 : tile<1x1xi32> -> tile<1x1024xi32>
    %90 = cmpi less_than_or_equal %83, %89, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %91 = constant <f32: -Infinity> : tile<1x1024xf32>
    %92 = select %90, %70, %91 : tile<1x1024xi1>, tile<1x1024xf32>
    %93 = reshape %6 : tile<f32> -> tile<1x1xf32>
    %94 = broadcast %93 : tile<1x1xf32> -> tile<1x1024xf32>
    %95 = subf %92, %94 rounding<nearest_even> : tile<1x1024xf32>
    %96 = exp %95 : tile<1x1024xf32>
    %97 = reshape %7 : tile<f32> -> tile<1x1xf32>
    %98 = broadcast %97 : tile<1x1xf32> -> tile<1x1024xf32>
    %99 = divf %96, %98 rounding<nearest_even> : tile<1x1024xf32>
    %100 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %101 = make_tensor_view %100, shape = [3, 1539], strides = [1539, 1] : tensor_view<3x1539xf32, strides=[1539, 1]>
    %102 = make_partition_view %101 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<3x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>
    %103, %104, %105 = get_tile_block_id : tile<i32>
    %106 = constant <i32: 2> : tile<i32>
    %107 = muli %104, %106 : tile<i32>
    %108 = store_view_tko weak %99, %102[%65, %107] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<3x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %109 = constant <i32: 1> : tile<i32>
    %110, %111 = load_view_tko weak %64[%65, %109] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<3x1539xf16, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf16>, token
    %112 = ftof %110 rounding<nearest_even> : tile<1x1024xf16> -> tile<1x1024xf32>
    %113 = constant <i32: 1024> : tile<i32>
    %114 = muli %109, %113 : tile<i32>
    %115 = reshape %114 : tile<i32> -> tile<1x1xi32>
    %116 = broadcast %115 : tile<1x1xi32> -> tile<1x1024xi32>
    %117 = iota : tile<1xi32>
    %118 = reshape %117 : tile<1xi32> -> tile<1x1xi32>
    %119 = broadcast %118 : tile<1x1xi32> -> tile<1x1024xi32>
    %120 = constant <i32: 0> : tile<1x1024xi32>
    %121 = muli %119, %120 : tile<1x1024xi32>
    %122 = addi %116, %121 : tile<1x1024xi32>
    %123 = iota : tile<1024xi32>
    %124 = reshape %123 : tile<1024xi32> -> tile<1x1024xi32>
    %125 = addi %122, %124 : tile<1x1024xi32>
    %126, %127, %128 = get_tile_block_id : tile<i32>
    %129 = addi %126, %arg1 : tile<i32>
    %130 = reshape %129 : tile<i32> -> tile<1x1xi32>
    %131 = broadcast %130 : tile<1x1xi32> -> tile<1x1024xi32>
    %132 = cmpi less_than_or_equal %125, %131, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %133 = constant <f32: -Infinity> : tile<1x1024xf32>
    %134 = select %132, %112, %133 : tile<1x1024xi1>, tile<1x1024xf32>
    %135 = subf %134, %94 rounding<nearest_even> : tile<1x1024xf32>
    %136 = exp %135 : tile<1x1024xf32>
    %137 = divf %136, %98 rounding<nearest_even> : tile<1x1024xf32>
    %138 = constant <i32: 2> : tile<i32>
    %139 = muli %104, %138 : tile<i32>
    %140 = constant <i32: 1> : tile<i32>
    %141 = addi %139, %140 : tile<i32>
    %142 = store_view_tko weak %137, %102[%65, %141] token=%108 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<3x1539xf32, strides=[1539, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
